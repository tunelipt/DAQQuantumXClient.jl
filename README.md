# DAQQuantumXClient.jl

Use HBM QuantumX modules from **64-bit Julia** or from **another computer**: a
[DAQCore](https://github.com/tunelipt/DAQCore.jl) input device that talks to the QuantumX server
of [DAQQuantumX.jl](https://github.com/tunelipt/DAQQuantumX.jl). The server runs in the 32-bit
Julia that HBM's DLL needs and does the acquisition; this package only needs Julia ≥ 1.11
(any word size, any OS) and DAQCore — no HBM software.

## Server

On the computer connected to the modules, in 32-bit Julia (see DAQQuantumX.jl):

```
pkg> app add https://github.com/tunelipt/DAQQuantumX.jl     # once, from 32-bit Julia
quantumx-server                                              # then, in a terminal
```

(`~/.julia/bin` must be on `PATH`; without the app:
`julia +release~x86 --project=path/to/DAQQuantumX.jl -m DAQQuantumX.Server`.)

The server accepts local clients only (`127.0.0.1:5600`). For other computers start it with
`quantumx-server --host 0.0.0.0 --token <secret>` and connect with the same token (keyword
`token` or the environment variable `QUANTUMX_SERVER_TOKEN`). The connection is not encrypted:
use it on a lab network.

## Installation

DAQCore is not registered either, and Pkg does not follow the `[sources]` of dependencies, so add
both:

```julia
using Pkg
Pkg.add([PackageSpec(url = "https://github.com/tunelipt/DAQCore.jl"),
         PackageSpec(url = "https://github.com/tunelipt/DAQQuantumXClient.jl")])
```

## Usage

The functions are those of DAQQuantumX's `DaqQuantumX`:

```julia
using DAQQuantumXClient, DAQCore

dev = DaqQuantumXClient("strain", ["192.168.0.219", "192.168.0.217"])        # local server
# dev = DaqQuantumXClient("strain", ips; server = "10.1.2.3", token = "secret")

module_info(dev)                       # modules: ip, sync master, analog connectors
daqaddinput(dev, [1:2, [8]]; names = ["u1", "u2", "force"])
daqconfigdev(dev; rate = 2400, time = 10)
set_filter(dev; characteristic = :butterworth, freq = 500)
set_sensor(dev, "force"; scale = (0 => 0, 2 => 500), unit = "N")
set_zero(dev, "force")
flash_led(dev, "force")

X = daqacquire(dev)                    # MeasData, channels × samples Matrix{Float32}

daqconfigdev(dev; rate = 600, time = 0)
daqstart(dev); k = 1
while isreading(dev)                   # e.g. a live plot with GLMakie
    Y = daqpeek(dev, k); k += size(Y, 2)
    sleep(0.1)
    k > 6000 && daqstop(dev)
end
X = daqread(dev)

close(dev)
```

* Warnings of the server and the modules (a rounded rate, a filter the module changed, …) appear
  as `QuantumX server: …` log messages; errors are thrown as `QXRemoteError` with the server's
  message.
* `set_filter`/`set_sensor` return the settings read back as named tuples (field names of
  QuantumX's `stSignalParams`/`stSensor`, enums as symbols).
* A module can be used by one client at a time. If a client disconnects (or crashes), the server
  stops its acquisition and disconnects its modules.
* `daqread` transfers the whole acquisition at the end: 4 bytes per sample and channel
  (8 channels × 19200 Hz ≈ 0.6 MB/s).

## Tests

```
julia --project=. test/runtests.jl                                         # offline (fake server)
QUANTUMX_SERVER=127.0.0.1:5600 QUANTUMX_TEST_IPS=192.168.0.219,192.168.0.217 julia --project=. test/runtests.jl
```

The hardware tests need a running server; they change the output rates and set them to 50 Hz at
the end.

## Protocol

`src/protocol.jl` (identical in DAQQuantumX.jl): length-prefixed frames with a small binary
encoding of plain values (numbers, strings, symbols, tuples, named tuples, vectors, `Float32`
matrices) — no Julia serialization, so the two sides can run different Julia versions and word
sizes, and receiving data never runs code. The server only executes a fixed list of operations.
