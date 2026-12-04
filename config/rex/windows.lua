-- Windows preview loads its palette from the local server, even on a WSL host.
-- Register the shared actions here and run their implementations on that host.
-- Home Manager embeds init.lua below so this file has no WSL filesystem dependency.
local function configure(...)
@workspace@
end

configure(function(definition)
  local name = definition.name
  definition.run = function(ctx, args)
    if not ctx.server then
      error("Connect to the WSL Rex host before running this action", 0)
    end
    local response, err = rex.call("client.action", {
      action = name,
      args = args,
      session_id = ctx.session_id,
      block_id = ctx.block_id,
      origin = (ctx.origin == "key" or ctx.origin == "palette") and ctx.origin or "api",
    })
    if not response then error(err, 0) end
    for _, queued in ipairs(response.client_actions or {}) do
      rex.client.queue(queued.action, queued.args)
    end
    return response.result
  end
  rex.action(definition)
end)
