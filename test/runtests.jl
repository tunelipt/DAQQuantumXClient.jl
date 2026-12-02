using Test, Sockets, Dates
using DAQQuantumXClient, DAQCore
const C = DAQQuantumXClient

# A fake server speaking the protocol: checks the client side without QuantumX hardware.
function fake_session(sock)
    req = C.readmsg(sock)
    @assert req[1] === :hello
    C.writemsg(sock, (:ok, (server = "fake", protocol = C.PROTOCOL_VERSION, session = 7), Tuple{Int64,String}[]))
    info = (name = "f", devtype = "QuantumX", modules = [(ip = "10.0.0.1", master = true)],
            channels = ["a", "b"], units = ["V", "N"], physchans = [(1, 1), (1, 3)],
            config = nothing, reading = false)
    X = Float32[1 2 3; 4 5 6]
    while !eof(sock)
        op, args, kw = C.readmsg(sock)
        logs = Tuple{Int64,String}[]
        resp = if op === :open
            (:ok, info, logs)
        elseif op === :info
            (:ok, info, logs)
        elseif op === :daqconfigdev
            push!(logs, (Int64(Base.CoreLogging.Warn.level), "rate rounded to $(kw.rate + 1)"))
            info = merge(info, (config = (rate = kw.rate + 1.0, time = kw.time, nsamples = 3),))
            (:ok, nothing, logs)
        elseif op === :daqaddinput
            info = merge(info, (channels = String.(kw.names),))
            (:ok, nothing, logs)
        elseif op === :daqread
            (:ok, (devname = "f", devtype = "QuantumX", rate = 600.0, nsamples = 3,
                   time = DateTime(2026, 12, 2), data = X, names = info.channels,
                   physchans = info.physchans, units = info.units), logs)
        elseif op === :daqpeek
            (:ok, isempty(args) ? X[:, end] : X[:, args[1]:end], logs)
        elseif op === :set_zero
            (:ok, [0.5, -1.0], logs)
        elseif op === :echo
            (:ok, (args, kw), logs)
        elseif op === :close
            (:ok, nothing, logs)
        else
            (:error, "unknown operation :$op", logs)
        end
        C.writemsg(sock, resp)
    end
    close(sock)
end

@testset "DAQQuantumXClient" begin
    @testset "protocol" begin
        x = (:op, (1, "x", :s, nothing, true, 2.5, 1.5f0, UInt64(2)^63, 0 => 1:3, [1, 2], ["a", "b"],
                   Float32[1 2; 3 4], Float64[1, 2], DateTime(2026, 12, 2, 10, 30)), (names = ["a"], t = ()))
        io = IOBuffer(); C.writemsg(io, x); seekstart(io)
        y = C.readmsg(io)
        @test y[1] === :op && y[3] == x[3]
        @test y[2][1:8] == x[2][1:8] && y[2][9] == (0 => [1, 2, 3]) && y[2][10] == [1, 2]
        @test y[2][11] isa Vector{String} && y[2][12] isa Matrix{Float32} && y[2][13] == [1.0, 2.0]
        @test y[2][14] == DateTime(2026, 12, 2, 10, 30)
        @test_throws ArgumentError C.writemsg(IOBuffer(), (1, 2im))
        # the protocol file must be the server's (DAQQuantumX.jl next to this package)
        server = joinpath(@__DIR__, "..", "..", "DAQQuantumX.jl", "src", "protocol.jl")
        isfile(server) && @test read(server, String) == read(joinpath(@__DIR__, "..", "src", "protocol.jl"), String)
    end

    @testset "fake server" begin
        srv = listen(ip"127.0.0.1", 0)
        port = Int(getsockname(srv)[2])
        t = @async fake_session(accept(srv))
        dev = DaqQuantumXClient("f", "10.0.0.1"; port)
        @test dev.server.session == 7
        @test daqchannels(dev) == ["a", "b"] && daqunits(dev) == ["V", "N"] && numchannels(dev) == 2
        @test devname(dev) == "f" && devtype(dev) == "QuantumX"
        @test_logs (:warn, r"QuantumX server: rate rounded to 601") daqconfigdev(dev; rate = 600, time = 1)
        @test dev.info.config.rate == 601.0
        daqaddinput(dev, [[1, 3]]; names = ["x", "y"])
        @test daqchannels(dev) == ["x", "y"]
        X = daqread(dev)
        @test X isa MeasData && X.data == Float32[1 2 3; 4 5 6] && samplingrate(X) == 600.0
        @test daqtime(X) == DateTime(2026, 12, 2) && X.units == ["V", "N"]
        @test daqpeek(dev, 2) == Float32[2 3; 5 6] && daqpeek(dev) == Float32[3, 6]
        @test set_zero(dev; target = [1, 2]) == [0.5, -1.0]
        @test C._request(dev, :echo, 1:2, "a" => [1]; scale = (0 => 0, 2 => 500)) ==
              (([1, 2], "a" => [1]), (scale = (0 => 0, 2 => 500),))
        err = try C._request(dev, :nope); nothing catch e; e end
        @test err isa QXRemoteError && occursin("unknown operation", sprint(showerror, err))
        @test isopen(dev)                          # an error reply keeps the connection
        close(dev)
        @test !isopen(dev)
        wait(t); close(srv)
    end

    if haskey(ENV, "QUANTUMX_SERVER") && haskey(ENV, "QUANTUMX_TEST_IPS")
        include("hardware.jl")
    end
end
