using Test
using TagBot
using TagBot: JSON

# Results of Jinja2, made by `record_templates.py`.
const RECORDED = JSON.parsefile(joinpath(@__DIR__, "templates.json"))

try_render(source) =
    try
        TagBot.render(TagBot.parse_template(source), RECORDED["data"])
    catch e
        e isa Union{TagBot.TemplateError,TagBot.Abort} || rethrow()
        e
    end

@testset "templates" begin
    @testset "$(first(case["template"], 60))" for case in RECORDED["cases"]
        result = try_render(case["template"])
        if haskey(case, "expected")
            @test result == case["expected"]
        else
            @test result isa TagBot.TemplateError
        end
    end
end
