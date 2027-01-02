# Base's process support can't be compiled with --trim, so programs are started through
# the C library, with their output going to files.

struct Output
    code::Int
    out::String
    err::String
end

"""
    run_program(args; stdin, timeout) -> Output

Run a program to completion. An exit code of 127 means that it could not be started, and
one of -1 that it did not finish within `timeout` seconds.
"""
function run_program(args::Vector{String}; stdin::String="", timeout::Float64=Inf)
    dir = mktempdir(; prefix="tagbot_run_")
    paths = [joinpath(dir, name) for name in ("in", "out", "err")]
    try
        write(paths[1], stdin)
        chmod(paths[1], 0o600)
        code = spawn_and_wait(args, paths, timeout)
        read_output(path) = isfile(path) ? read(path, String) : ""
        return Output(code, read_output(paths[2]), read_output(paths[3]))
    finally
        rm(dir; recursive=true, force=true)
    end
end

function spawn_and_wait(args::Vector{String}, paths::Vector{String}, timeout::Float64)
    # Large enough for posix_spawn_file_actions_t on all platforms.
    actions = zeros(UInt8, 256)
    write_flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT |
        Base.Filesystem.JL_O_TRUNC
    @ccall posix_spawn_file_actions_init(actions::Ptr{UInt8})::Cint
    for (fd, path) in enumerate(paths)
        flags = fd == 1 ? Base.Filesystem.JL_O_RDONLY : write_flags
        @ccall posix_spawn_file_actions_addopen(
            actions::Ptr{UInt8}, (fd - 1)::Cint, path::Cstring, flags::Cint, 0o600::Cuint
        )::Cint
    end
    pid = Ref{Cint}(0)
    GC.@preserve args begin
        argv = Ptr{UInt8}[pointer(a) for a in args]
        push!(argv, C_NULL)
        environ = unsafe_load(cglobal(:environ, Ptr{Ptr{UInt8}}))
        failure = @ccall posix_spawnp(
            pid::Ptr{Cint}, args[1]::Cstring, actions::Ptr{UInt8}, C_NULL::Ptr{Cvoid},
            argv::Ptr{Ptr{UInt8}}, environ::Ptr{Ptr{UInt8}},
        )::Cint
    end
    @ccall posix_spawn_file_actions_destroy(actions::Ptr{UInt8})::Cint
    failure == 0 || return 127
    return wait_for(pid[], timeout)
end

function wait_for(pid::Cint, timeout::Float64)
    status = Ref{Cint}(0)
    deadline = time() + timeout
    nohang = Cint(1)
    delay = 0.001
    while true
        flags = isfinite(timeout) ? nohang : Cint(0)
        r = @ccall waitpid(pid::Cint, status::Ptr{Cint}, flags::Cint)::Cint
        if r == pid
            signal = status[] & 0x7f
            return signal == 0 ? Int((status[] >> 8) & 0xff) : 128 + Int(signal)
        elseif r == -1
            Libc.errno() == Libc.EINTR || return 127
        elseif time() > deadline
            @ccall kill(pid::Cint, 9::Cint)::Cint
            @ccall waitpid(pid::Cint, status::Ptr{Cint}, 0::Cint)::Cint
            return -1
        else
            sleep(delay)
            delay = min(2delay, 0.1)
        end
    end
end
