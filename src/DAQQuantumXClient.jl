"""
    DAQQuantumXClient

Client of the QuantumX server of [DAQQuantumX.jl](https://github.com/tunelipt/DAQQuantumX.jl)
(`DAQQuantumX.Server`, app `quantumx-server`): acquire from HBM QuantumX modules in any Julia
(64 bit, other computers) while the server runs in the 32-bit Julia that the HBM DLL needs.

[`DaqQuantumXClient`](@ref) is a [DAQCore](https://github.com/tunelipt/DAQCore.jl) input
device with the same functions as DAQQuantumX's `DaqQuantumX`.
"""
module DAQQuantumXClient

using Sockets, Dates, Logging
using DAQCore

include("protocol.jl")

export DaqQuantumXClient, QXRemoteError, module_info,
       set_filter, set_sensor, set_zero, set_led_mode, flash_led
export daqaddinput, daqconfig, daqconfigdev, daqstart, daqread, daqacquire, daqstop,
       isreading, samplesread, numchannels, daqchannels, daqunits, devname, devtype, daqpeek

const DEFAULT_PORT = 5600

"Error reported by the QuantumX server (the message is the server's `showerror` text)."
struct QXRemoteError <: Exception
    op::Symbol
    msg::String
end
Base.showerror(io::IO, e::QXRemoteError) = print(io, "QuantumX server (", e.op, "): ", e.msg)

# ------------------------------------------------------------------ connection

mutable struct Connection
    sock::TCPSocket
    lock::ReentrantLock
    server::String
end

function _emit(logs)
    for (level, msg) in logs
        @logmsg LogLevel(Int(level)) "QuantumX server: $msg"
    end
end

# one request/response; the lock keeps concurrent tasks from interleaving them
function _request(c::Connection, op::Symbol, args...; kw...)
    lock(c.lock) do
        isopen(c.sock) || error("the connection to the QuantumX server ($(c.server)) is closed")
        local resp
        try
            writemsg(c.sock, (op, args, values(kw)))
            resp = readmsg(c.sock)
        catch e
            e isa ArgumentError && rethrow()     # argument not sendable; nothing was sent
            close(c.sock)
            e isa Union{EOFError,Base.IOError} &&
                error("lost the connection to the QuantumX server ($(c.server)); the server " *
                      "stopped the acquisition and disconnected the modules")
            rethrow()
        end
        status, val, logs = resp
        _emit(logs)
        status === :ok || throw(QXRemoteError(op, val))
        return val
    end
end

# ------------------------------------------------------------------ device

"""
    DaqQuantumXClient(name, ips; server = "127.0.0.1", port = 5600, token, qxport)

Connect to a QuantumX server (`quantumx-server` / `DAQQuantumX.Server.serve`) at
`server:port` and through it to the QuantumX modules `ips` (one address or a vector; for
several modules one must be the sync master). Works like DAQQuantumX's `DaqQuantumX`:
initially all connectors in analog input mode are selected; see [`daqaddinput`](@ref),
[`daqconfigdev`](@ref), [`daqacquire`](@ref), [`daqstart`](@ref)/[`daqread`](@ref),
[`daqpeek`](@ref), [`set_filter`](@ref), [`set_sensor`](@ref), [`set_zero`](@ref),
[`flash_led`](@ref). `close(dev)` disconnects the modules and the server connection.

`token` (default: environment variable `QUANTUMX_SERVER_TOKEN`) is needed if the server
was started with one. `qxport` is the modules' TCP port if not the default. Warnings of the
server (e.g. a rate the module rounded) are shown as `QuantumX server: …` log messages.
If the connection is lost, the server stops the acquisition and disconnects the modules.
"""
mutable struct DaqQuantumXClient <: AbstractInputDev
    name::String
    conn::Connection
    "server information (versions, session)"
    server::NamedTuple
    "device information from the server: modules, channels, units, physchans, config"
    info::NamedTuple
end

function DaqQuantumXClient(name::AbstractString, ips; server::AbstractString = "127.0.0.1",
                           port::Integer = DEFAULT_PORT,
                           token::Union{Nothing,AbstractString} = get(ENV, "QUANTUMX_SERVER_TOKEN", nothing),
                           qxport::Union{Nothing,Integer} = nothing)
    ips = ips isa AbstractString ? [String(ips)] : String.(collect(ips))
    sock = try
        connect(server, port)
    catch e
        error("cannot connect to the QuantumX server at $server:$port (is quantumx-server running?): " *
              sprint(showerror, e))
    end
    c = Connection(sock, ReentrantLock(), "$server:$port")
    try
        srv = _request(c, :hello, PROTOCOL_VERSION, token)
        info = qxport === nothing ? _request(c, :open, String(name), ips) :
                                    _request(c, :open, String(name), ips; port = qxport)
        return DaqQuantumXClient(String(name), c, srv, info)
    catch
        close(sock)
        rethrow()
    end
end

DaqQuantumXClient(name::AbstractString, ip::AbstractString; kw...) = DaqQuantumXClient(name, [ip]; kw...)

_request(dev::DaqQuantumXClient, op::Symbol, args...; kw...) = _request(dev.conn, op, args...; kw...)

# refresh the cached channel/configuration information
_refresh!(dev::DaqQuantumXClient) = (dev.info = _request(dev, :info); nothing)

"Stop a running acquisition, disconnect the modules and close the server connection."
function Base.close(dev::DaqQuantumXClient)
    isopen(dev.conn.sock) || return nothing
    try
        _request(dev, :close)
    finally
        close(dev.conn.sock)
    end
    return nothing
end

Base.isopen(dev::DaqQuantumXClient) = isopen(dev.conn.sock)

function Base.show(io::IO, dev::DaqQuantumXClient)
    print(io, "DaqQuantumXClient via ", dev.conn.server)
    if isopen(dev)
        print(io, " (session ", dev.server.session, ")\n", _request(dev, :show))
    else
        print(io, " (closed)")
    end
end

"""
    module_info(dev::DaqQuantumXClient)

Modules of the device: IP address, whether it is the sync master, `SyncStatus` and the
connectors in analog input mode.
"""
module_info(dev::DaqQuantumXClient) = _request(dev, :modules)

DAQCore.devname(dev::DaqQuantumXClient) = dev.name
DAQCore.devtype(dev::DaqQuantumXClient) = String(dev.info.devtype)
DAQCore.numchannels(dev::DaqQuantumXClient) = length(dev.info.channels)
DAQCore.daqchannels(dev::DaqQuantumXClient) = String[c for c in dev.info.channels]
DAQCore.daqunits(dev::DaqQuantumXClient) = String[u for u in dev.info.units]
DAQCore.isreading(dev::DaqQuantumXClient) = _request(dev, :isreading)::Bool
DAQCore.samplesread(dev::DaqQuantumXClient) = Int(_request(dev, :samplesread))

"""
    daqaddinput(dev::DaqQuantumXClient; names = nothing)
    daqaddinput(dev::DaqQuantumXClient, connectors; names = nothing)
    daqaddinput(dev::DaqQuantumXClient, ip => connectors, ...; names = nothing)

Select the connectors to acquire (all in analog input mode; one collection per module; or
per module address). See DAQQuantumX's `daqaddinput`.
"""
function DAQCore.daqaddinput(dev::DaqQuantumXClient, args...; names = nothing)
    _request(dev, :daqaddinput, args...; names = names === nothing ? nothing : String.(collect(names)))
    _refresh!(dev)
end

"""
    daqconfigdev(dev::DaqQuantumXClient; rate = 2400, time = 10)

Output rate (Hz) and measuring time (s; `0`: until `daqstop`). The modules round the rate; the
actual one is used (with a warning).
"""
DAQCore.daqconfigdev(dev::DaqQuantumXClient; kw...) = (_request(dev, :daqconfigdev; kw...); _refresh!(dev))
DAQCore.daqconfig(dev::DaqQuantumXClient; kw...) = (_request(dev, :daqconfig; kw...); _refresh!(dev))

"Start an acquisition on the server and return immediately."
DAQCore.daqstart(dev::DaqQuantumXClient) = (_request(dev, :daqstart); nothing)
"End a running acquisition; its data remain available to `daqread`."
DAQCore.daqstop(dev::DaqQuantumXClient) = (_request(dev, :daqstop); nothing)

"""
    daqread(dev::DaqQuantumXClient) -> MeasData

Wait for the acquisition to end (a continuous one is stopped) and transfer its data.
"""
DAQCore.daqread(dev::DaqQuantumXClient) = _measdata(_request(dev, :daqread))

"Acquire for the configured time and return the data."
DAQCore.daqacquire(dev::DaqQuantumXClient) = _measdata(_request(dev, :daqacquire))

"""
    daqpeek(dev::DaqQuantumXClient, first) -> Matrix{Float32}
    daqpeek(dev::DaqQuantumXClient) -> Vector{Float32}

Samples `first:samplesread(dev)` of the current (or last) acquisition (channels × samples), or
the latest sample of each channel, without disturbing the acquisition. For live views:

```julia
daqstart(dev); k = 1
while isreading(dev)
    X = daqpeek(dev, k); k += size(X, 2)    # new samples only
    sleep(0.1)
end
```
"""
DAQCore.daqpeek(dev::DaqQuantumXClient, first::Integer) = _request(dev, :daqpeek, Int64(first))::Matrix{Float32}
DAQCore.daqpeek(dev::DaqQuantumXClient) = _request(dev, :daqpeek)::Vector{Float32}

function _measdata(v)
    chans = DaqChannels(String[n for n in v.names], [(Int(a), Int(b)) for (a, b) in v.physchans])
    return MeasData(String(v.devname), String(v.devtype), DaqSamplingRate(v.rate, Int(v.nsamples), v.time),
                    v.data::Matrix{Float32}, chans, String[u for u in v.units])
end

# ------------------------------------------------------------------ channel settings

"""
    set_filter(dev::DaqQuantumXClient, channels = nothing; type = :lowpass, characteristic, freq)

Filter of the selected channels (all, or channel names/numbers): `type` `:lowpass`,
`:highpass` or `:off`; `characteristic` `:bessel` or `:butterworth`; `freq` the cutoff in Hz.
Returns the signal parameters read back (named tuples). The modules do not filter when reducing
to the output rate: choose a lowpass cutoff well below half the rate. See DAQQuantumX's
`set_filter`.
"""
function set_filter(dev::DaqQuantumXClient, channels = nothing; kw...)
    v = _request(dev, :set_filter, channels; kw...)
    _refresh!(dev)
    return v
end

"""
    set_sensor(dev::DaqQuantumXClient, channels = nothing; type, range, excitation, bridge,
               wiring, tc, pt, scale, unit)

Sensor settings of the selected channels, e.g. `type = :voltage, range = 10` or
`scale = (0 => 0, 2 => 500), unit = "N"`. Returns the settings read back (named tuples); the
channel units follow. See DAQQuantumX's / QuantumX's `set_sensor`.
"""
function set_sensor(dev::DaqQuantumXClient, channels = nothing; kw...)
    v = _request(dev, :set_sensor, channels; kw...)
    _refresh!(dev)
    return v
end

"""
    set_zero(dev::DaqQuantumXClient, channels = nothing; target = nothing) -> Vector{Float64}

Zero (tare) the selected channels: they then read 0 (or `target`, one value or one per
channel). Returns the stored offsets.
"""
set_zero(dev::DaqQuantumXClient, channels = nothing; target = nothing) =
    _request(dev, :set_zero, channels; target = target isa AbstractVector ? Float64.(target) : target)

"""
    set_led_mode(dev::DaqQuantumXClient, [channels,] mode)

Connector LEDs of the selected channels: `:green`, `:orange`, `:red` (blinking until reset) or
`:normal`.
"""
set_led_mode(dev::DaqQuantumXClient, mode::Union{Symbol,Integer}) = set_led_mode(dev, nothing, mode)
set_led_mode(dev::DaqQuantumXClient, channels, mode::Union{Symbol,Integer}) =
    (_request(dev, :set_led_mode, channels, mode); nothing)

"""
    flash_led(dev::DaqQuantumXClient, channels = nothing; color = :green, duration = 5)

Blink the connector LEDs of the selected channels for `duration` seconds.
"""
flash_led(dev::DaqQuantumXClient, channels = nothing; kw...) = (_request(dev, :flash_led, channels; kw...); nothing)

end # module
