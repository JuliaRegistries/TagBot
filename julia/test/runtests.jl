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

@testset "dates" begin
    date = TagBot.DateTime(2024, 2, 29, 23, 30, 5)
    for s in ("2024-02-29T23:30:05Z", "2024-02-29T23:30:05.123Z", "2024-02-29 23:30:05 +0000",
              "2024-03-01T01:00:05+01:30", "2024-02-29T18:30:05-0500")
        @test TagBot.parse_date(s) == date
    end
    @test TagBot.parse_date("") === nothing
    @test TagBot.parse_date("2024-02-29") === nothing
    @test TagBot.date_string(date) == "2024-02-29T23:30:05"
    @test TagBot.date_string(TagBot.EPOCH) == "1970-01-01T00:00:00"
end

@testset "Base64" begin
    @test TagBot.base64_decode("") == ""
    @test TagBot.base64_decode("SGk=") == "Hi"
    @test TagBot.base64_decode("w6kg\nSGVs\r\nbG8=\n") == "é Hello"
    @test TagBot.base64_decode("SGk") === nothing # no padding
    @test TagBot.base64_decode("SGVsb") === nothing
    @test TagBot.base64_decode("/w==") === nothing # not UTF-8
end

@testset "retry delays" begin
    delay(status, message="", attempt=1; headers...) = TagBot.retry_delay(
        TagBot.Response(status, "", [replace(string(k), "_" => "-") => v for (k, v) in headers]),
        message, attempt,
    )
    @test delay(404) === nothing
    @test delay(403, "Resource not accessible by integration") === nothing
    @test delay(500) == 0.1
    @test delay(500, "", 3) == 0.4
    @test delay(502, "", 10) == 5.0
    @test delay(503; Retry_After="7") == 7.0
    @test delay(403; Retry_After="7") == 7.0
    @test delay(403, "You have exceeded a secondary rate limit.") == 60.0
    limited = "API rate limit exceeded for user"
    @test delay(403, limited) == 0.1
    @test delay(429, limited; X_RateLimit_Reset="0") == 0.1
    @test 90 < delay(403, limited; X_RateLimit_Reset=string(round(Int, time()) + 100)) < 102
end
