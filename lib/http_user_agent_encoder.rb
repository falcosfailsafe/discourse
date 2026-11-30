# frozen_string_literal: true

module HttpUserAgentEncoder
  def self.ensure_utf8(user_agent)
    return "" unless user_agent

    if user_agent.encoding != Encoding::UTF_8
      user_agent =
        if user_agent.frozen?
          user_agent.encode("utf-8", invalid: :replace, undef: :replace)
        else
          user_agent.encode!("utf-8", invalid: :replace, undef: :replace)
        end
      user_agent.scrub!
    elsif !user_agent.valid_encoding?
      user_agent = user_agent.frozen? ? user_agent.scrub : user_agent.scrub!
    end

    user_agent || ""
  end
end
