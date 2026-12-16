"Decode a private key that may be given in Base64."
function decode_private_key(key::String)
    key = String(strip(key))
    occursin("PRIVATE KEY", key) && return key
    decoded = base64_decode(key)
    decoded === nothing || return decoded
    throw(Abort(
        "Key does not appear to be a valid private key. Expected either a PEM-formatted " *
        "key (starting with '-----BEGIN ... PRIVATE KEY-----') or a valid " *
        "Base64-encoded key. Make sure the secret holds the private key, not the " *
        "public key.",
    ))
end

function check_ssh_key(key::String)
    if isempty(strip(key))
        log_warning("SSH key is empty")
    elseif !occursin(r"-----BEGIN (?:(?:OPENSSH|RSA|DSA|EC) )?PRIVATE KEY-----", key)
        log_warning(
            "SSH key does not appear to be a valid private key. Expected a key starting " *
            "with '-----BEGIN ... PRIVATE KEY-----'. Make sure you're using the private " *
            "key, not the public key.",
        )
    end
    return nothing
end

"Write a file that only we can read, and that lasts until the container stops."
function private_file(name::String, contents::String, mode::UInt16=0o400)
    path = joinpath(mktempdir(; prefix="tagbot_$(name)_", cleanup=false), name)
    touch(path)
    chmod(path, 0o600)
    write(path, contents)
    chmod(path, mode)
    return path
end

"Make a clone use an SSH key. The clone defaults to the one of the package."
function configure_ssh(r::Repo, key::String, password::String, dir::String="")
    key = decode_private_key(key)
    check_ssh_key(key)
    isempty(dir) && git(r.git, "remote", "set-url", "origin", ssh_url(r.remote))
    # SSH keys must end with a single newline.
    key_file = private_file("key", strip(key) * "\n")
    scan = run_program(["ssh-keyscan", "-t", "rsa", r.hostname])
    scan.code == 0 || throw(Abort("Could not get the SSH host key of $(r.hostname)"))
    hosts_file = private_file("hosts", scan.out)
    command = "ssh -i $key_file -o UserKnownHostsFile=$hosts_file"
    log_debug("SSH command: $command")
    git(r.git, "config", "core.sshCommand", command; dir)
    isempty(password) || add_to_ssh_agent(key_file, password)
    test_ssh_connection(command, r.hostname)
    return nothing
end

"Start an agent that knows the key, so that its password isn't needed again."
function add_to_ssh_agent(key_file::String, password::String)
    agent = run_program(["ssh-agent", "-s"])
    agent.code == 0 || throw(Abort("Starting the SSH agent failed"))
    for m in eachmatch(r"(SSH_\w+)=([^;]+);", agent.out)
        ENV[something(m[1])] = something(m[2])
    end
    # ssh-add can't read a password from a file, but it can run a program that does.
    password_file = private_file("password", password)
    askpass = private_file("askpass", "#!/bin/sh\ncat '$password_file'\n", 0o500)
    ENV["SSH_ASKPASS"] = askpass
    ENV["SSH_ASKPASS_REQUIRE"] = "force"
    r = run_program(["ssh-add", key_file]; timeout=30.0)
    delete!(ENV, "SSH_ASKPASS")
    delete!(ENV, "SSH_ASKPASS_REQUIRE")
    rm(password_file; force=true)
    r.code == 0 && return nothing
    throw(Abort("Adding the SSH key failed, the password may be wrong: " * strip(r.err)))
end

function test_ssh_connection(command::String, host::String)
    args = String[String(x) for x in split(command, ' ')]
    r = run_program([args; "-T"; "git@$host"]; timeout=30.0)
    output = lowercase(r.out * r.err)
    if r.code == -1
        log_warning("SSH connection test timed out")
    elseif occursin("successfully authenticated", output)
        log_info("SSH key authentication successful")
    elseif occursin("permission denied", output)
        log_warning("SSH key authentication failed: Permission denied. Verify the deploy " *
                    "key is added to the repository and has write access.")
    else
        log_debug("SSH test output: $output")
    end
    return nothing
end

"Run GnuPG, with the password on the first line of its input if there is one."
function run_gpg(args::Vector{String}, password::String, input::String)
    command = ["gpg", "--status-fd", "2", "--no-tty", "--batch"]
    if !isempty(password)
        append!(command, ["--pinentry-mode", "loopback", "--passphrase-fd", "0"])
        input = password * "\n" * input
    end
    return run_program([command; args]; stdin=input)
end

"Make the package's clone sign tags."
function configure_gpg(r::Repo, key::String, password::String)
    home = mktempdir(; prefix="tagbot_gpg_", cleanup=false)
    ENV["GNUPGHOME"] = home
    log_debug("Set GNUPGHOME to $home")
    result = run_gpg(["--import"], password, decode_private_key(key))
    m = match(r"\[GNUPG:\] IMPORT_OK (\d+) (\w+)", result.err)
    secret = match(r"\[GNUPG:\] IMPORT_RES(?: \d+){10} (\d+)", result.err)
    if m === nothing || secret === nothing || secret[1] != "1"
        log_warning(result.err)
        throw(Abort("Importing key failed"))
    end
    key_id = String(something(m[2]))
    log_debug("GPG key ID: $key_id")
    if !isempty(password)
        # Sign something to make the agent remember the password for tags.
        result = run_gpg(["--clearsign"], password, "test")
        if !occursin("[GNUPG:] SIG_CREATED", result.err)
            log_warning(result.err)
            throw(Abort("Testing GPG key failed"))
        end
    end
    r.git.sign = true
    git(r.git, "config", "user.signingKey", key_id)
    return nothing
end
