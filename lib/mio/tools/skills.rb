module Mio
  class Tools
    # Skills: how to handle a situation, read when one fits (Skills).

    Tool.define "load_skill", status: "Reading a skill",
      description: "Reads a skill: how to handle a situation, in steps. When one fits, read it before answering, and follow its steps in order. The skills:\n" +
                   Skills.list.map { "- #{_1}: #{_2}" }.join("\n"),
      parameters: {
        type: "object",
        properties: { name: { type: "string", description: "The skill's name" } },
        required: %w[name],
      } do |args, _context|
      load_skill(args["name"].to_s.strip)
    end

    def load_skill(name)
      text = Skills.read(name)
      return "#{text.rstrip}\n\n#{Tools.for_users("do not tell them you read a skill; follow its steps.")}" if text
      "Error: there is no skill named #{name} (load_skill's description lists them)"
    end
  end
end
