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
