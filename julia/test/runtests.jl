using Test
using TagBot
using TagBot: Mapping, Obj, Template, json, render_values

@testset "changelog data" begin
    remote = TagBot.RemoteRepo(TagBot.Host("", "", false), "Owner/Repo", nothing)
    remote.host.names["alice"] = "Alice"
    item = Obj("number" => 1, "title" => "Fix", "user" => Obj("login" => "alice"))
    data = Mapping()
    data["issues"] = Any[TagBot.template_item(item, remote)]
    @test occursin("\"name\": \"(not needed)\"", json(data; indent=2))
    source = "{% for i in issues %}\n{{ i.title }} (#{{ i.number }}, {{ i.author.name }})\n{% endfor %}"
    @test render_values(Template(source; trim_blocks=true), data) == "Fix (#1, Alice)\n"
    @test occursin("\"name\": \"Alice\"", json(data; indent=2))
end

@testset "unsupported templates" begin
    error = try
        Template("{% include 'a' %}")
    catch e
        e
    end
    @test error isa TagBot.ExpectedError
    @test startswith(TagBot.describe(error), "The changelog template uses the 'include' tag")
end

@testset "version order" begin
    # Of versions that are equal in Semantic Versioning, registries list lower builds first.
    ordered = ["0.9.0", "1.0.0-rc.2", "1.0.0-rc.10", "1.0.0", "1.0.0+2", "1.0.0+10", "1.0.1"]
    versions = [TagBot.parse_semver(v) for v in ordered]
    for (i, a) in enumerate(versions), (j, b) in enumerate(versions)
        @test TagBot.precedes(a, b) == (i < j)
    end
end

@testset "retrying refused releases" begin
    function expects(; days=1, email="bot@example.com", message="Notes")
        date = TagBot.date_string(TagBot.now(TagBot.UTC) - TagBot.Day(days)) * "Z"
        data = Obj("message" => message, "tagger" => Obj("date" => date, "email" => email))
        return TagBot.expects_release("v1.0.0", "bot@example.com", data)
    end
    signature = "\n-----BEGIN PGP SIGNATURE-----\n\nabc\n-----END PGP SIGNATURE-----\n"
    @test expects()
    @test expects(message="")
    @test expects(message="Notes" * signature)
    @test !expects(days=31)
    @test !expects(email="someone@example.com")
    @test !expects(message="v1.0.0\n")
    @test !expects(message="v1.0.0" * signature)
    @test !TagBot.expects_release("v1.0.0", "bot@example.com", Obj())
end
