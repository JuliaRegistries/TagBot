# Publishes a release of TagBot. This runs in the workflow publish.yml.

const ROOT = dirname(@__DIR__)
const PROJECT = joinpath(ROOT, "julia", "Project.toml")
const MANIFEST = joinpath(ROOT, "julia", "Manifest.toml")

git(args...) = run(`git -C $ROOT $args`)

"Replace the first match in a file, or all of them."
function replace_in(path::String, change::Pair; count::Int=typemax(Int))
    old = read(path, String)
    occursin(change.first, old) || error("$(change.first) was not found in $path")
    write(path, replace(old, change; count))
end

function configure_ssh(repo::String)
    key, io = mktemp()
    println(io, strip(ENV["SSH_KEY"]))
    close(io)
    chmod(key, 0o400)
    hosts, io = mktemp()
    run(pipeline(`ssh-keyscan -t rsa github.com`; stdout=io, stderr=devnull))
    close(io)
    git("remote", "set-url", "origin", "git@github.com:$repo.git")
    git("config", "core.sshCommand", "ssh -i $key -o UserKnownHostsFile=$hosts")
end

const VERSION_LINE = r"^version = \"(.*)\"$"m

function next_version(bump::String)
    v = VersionNumber(match(VERSION_LINE, read(PROJECT, String))[1])
    bump == "major" && return VersionNumber(v.major + 1)
    bump == "minor" && return VersionNumber(v.major, v.minor + 1)
    bump == "patch" && return VersionNumber(v.major, v.minor, v.patch + 1)
    error("Invalid bump: $bump")
end

"The names that move to each new version."
floating(v::VersionNumber) = ["latest", "$(v.major)", "$(v.major).$(v.minor)"]

"Build and push the image of a version, and get its digest."
function push_image(image::String, v::VersionNumber)
    login = `docker login --username $(ENV["DOCKER_USERNAME"]) --password-stdin
        $(first(split(image, '/')))`
    run(pipeline(login; stdin=IOBuffer(ENV["DOCKER_PASSWORD"])))
    run(`docker build --tag $image:$v $ROOT`)
    run(`docker push $image:$v`)
    ref = readchomp(`docker inspect --format '{{index .RepoDigests 0}}' $image:$v`)
    m = match(r"@(sha256:\w+)$", ref)
    m === nothing && error("Could not determine the digest of $image:$v from $ref")
    return String(m[1])
end

"Commit the changes to master and give the commit."
function commit_all(message::String)
    git("commit", "--all", "--message", message)
    git("push", "origin", "master")
    return readchomp(`git -C $ROOT rev-parse HEAD`)
end

function publish(repo::String, image::String, bump::String)
    configure_ssh(repo)
    v = next_version(bump)
    replace_in(PROJECT, VERSION_LINE => "version = \"$v\""; count=1)
    replace_in(MANIFEST, r"(\[\[deps\.TagBot\]\]\n(?:.+\n)*?version = ).*" =>
               SubstitutionString("\\1\"$v\""))
    digest = push_image(image, v)
    replace_in(joinpath(ROOT, "action.yml"),
               r"image: docker://\S+" => "image: docker://$image:$v@$digest")
    sha = commit_all("Release $v")
    for name in ["latest"; "v" .* [floating(v)[2:end]; string(v)]]
        git("tag", "--force", name, sha)
    end
    git("push", "origin", "--tags", "--force")
    run(`gh release create v$v --repo $repo --title v$v --target $sha --generate-notes`)
    for name in floating(v)
        run(`docker tag $image:$v $image:$name`)
        run(`docker push $image:$name`)
    end
    # Pin refs after everything that uses GITHUB_TOKEN: this commit modifies
    # .github/workflows/tagbot.yml, and pushing workflow file changes to the
    # default branch is suspected of invalidating the running GITHUB_TOKEN.
    for path in ["example.yml", ".github/workflows/tagbot.yml", "README.md"]
        replace_in(joinpath(ROOT, path), r"uses: JuliaRegistries/TagBot@[^\s#]+(?:\s*#[^\n]*)?" =>
                   "uses: JuliaRegistries/TagBot@$sha # v$v")
    end
    commit_all("Pin action refs to v$v")
end

publish(ENV["GITHUB_REPOSITORY"], ENV["DOCKER_IMAGE"], ENV["BUMP"])
