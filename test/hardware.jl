# Needs a running server and modules:
#   QUANTUMX_SERVER=127.0.0.1:5600 QUANTUMX_TEST_IPS=192.168.0.219,192.168.0.217 julia --project=. test/runtests.jl
# Changes the output rates of the modules' analog connectors and sets them to 50 Hz at the end.
@testset "hardware" begin
    host, p = split(ENV["QUANTUMX_SERVER"], ':')
    port = parse(Int, p)
    ips = String.(split(ENV["QUANTUMX_TEST_IPS"], ','))
    dev = DaqQuantumXClient("hw", ips; server = host, port)
    try
        mi = module_info(dev)
        @test length(mi) == length(ips) && count(m -> m.master, mi) == 1
        @test numchannels(dev) > 0 && length(daqunits(dev)) == numchannels(dev)

        # a second client cannot use the same modules
        err = try DaqQuantumXClient("other", ips[1]; server = host, port); nothing catch e; e end
        @test err isa QXRemoteError && occursin("in use", err.msg)

        daqaddinput(dev, [[c] for c in (m.analog[1] for m in mi)])
        @test numchannels(dev) == length(ips)
        # the server's warnings arrive as log messages (500 Hz is rounded up to 600 Hz)
        @test_logs (:warn, r"QuantumX server: output rate 600") match_mode = :any daqconfigdev(dev; rate = 500, time = 1)
        @test dev.info.config.rate == 600
        X = daqacquire(dev)
        @test size(X.data) == (length(ips), 600) && samplingrate(X) == 600

        # continuous: the samples peeked during the acquisition equal those read at the end
        daqconfigdev(dev; rate = 600, time = 0)
        daqstart(dev); k = 1; parts = Matrix{Float32}[]
        t0 = time()
        while time() - t0 < 2
            Y = daqpeek(dev, k); k += size(Y, 2); push!(parts, Y)
            sleep(0.1)
        end
        X = daqread(dev)
        P = reduce(hcat, parts)
        @test size(P, 2) > 600 && isequal(P, X.data[:, 1:size(P, 2)])
        @test !isreading(dev)
        flash_led(dev; duration = 0.5)
    finally
        try daqconfigdev(dev; rate = 50, time = 1) catch end
        close(dev)
    end

    # a client that disappears during an acquisition: the server stops it and frees the modules
    dev = DaqQuantumXClient("hw", ips; server = host, port)
    daqconfigdev(dev; rate = 50, time = 0)
    daqstart(dev)
    close(dev.conn.sock)                      # no :close request
    sleep(3)
    dev = DaqQuantumXClient("hw", ips; server = host, port)
    @test !isreading(dev)
    close(dev)
end
