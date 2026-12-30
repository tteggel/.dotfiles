{ config, pkgs, lib, inputs, ... }: let
  # Where skills go. Claude Code reads skills only from its config directory,
  # one per login (home/claude.nix). Every other agent reads ~/.agents/skills:
  # Codex (its current user location; ~/.codex/skills is deprecated), Cursor's
  # CLI, the Antigravity CLI (from 1.5.16) and Grok. Nothing goes in
  # ~/.codex/skills or ~/.claude/skills: Codex and Cursor read those too and
  # would list each skill twice.
  targets = {
    claude = [ ".claude-personal/skills" ".claude-work/skills" ];
    shared = [ ".agents/skills" ];
  };

  # Each skill:
  #
  #   { name = "<directory name>";        # must match the SKILL.md `name`
  #     src = <flake input>;
  #     subpath = "<directory holding SKILL.md>";
  #     invocation = "auto" | "manual";   # default "auto"
  #     for = [ "claude" "shared" ];      # default: every target above
  #   }
  #
  # "auto": the agent sees the description in every session and loads the
  # skill when it judges it relevant. "manual": the description stays out of
  # the agent's context, and the skill loads only when you ask for it: /name
  # in Claude, Cursor and Antigravity, $name in Codex. Moving a skill between
  # the two means moving it between the lists below.
  #
  # GitHub-sourced skills come from `flake = false` inputs in flake.nix. Run
  # `nix flake update <input>` to bump one.
  from = input: name: { inherit name; src = inputs.${input}; subpath = "skills/${name}"; };
  manual = skill: skill // { invocation = "manual"; };

  skills =
    # Working discipline: short skills whose triggers are the moments they
    # matter (a bug, a claim that something works, review feedback).
    map (from "superpowers") [
      "receiving-code-review"
      "systematic-debugging"
      "test-driven-development"
      "verification-before-completion"
    ]
    ++ [
      # Same SKILL.md as Claude's frontend-design plugin, so don't also enable
      # that plugin or Claude lists the skill twice.
      (from "anthropic-skills" "frontend-design")
    ]
    # Only the personal profile provides the Chrome endpoint and document tools.
    ++ lib.optionals config.agents.desktopTools ([
      (from "addy-agent-skills" "browser-testing-with-devtools")
    ] ++ map (from "anthropic-skills") [ "docx" "pdf" "pptx" "xlsx" ])
    # Reference skills: loaded only when asked for.
    ++ map (name: manual (from "addy-agent-skills" name)) [
      "accessibility-engineering"
      "api-and-interface-design"
      "ci-cd-and-automation"
      "deprecation-and-migration"
      "documentation-and-adrs"
      "doubt-driven-development"
      "interview-me"
      "observability-and-instrumentation"
      "performance-optimization"
      "security-and-hardening"
    ]
    # Claude only: Codex ships its own skill-creator, so a second one would
    # show up twice there.
    ++ [ (manual (from "anthropic-skills" "skill-creator") // { for = [ "claude" ]; }) ];

  # Every skill is copied into a store path of its own. Linked in place, a
  # skill sits inside its whole source repository, and Codex follows the link,
  # finds that repository's .codex-plugin manifest (superpowers and
  # addy-agent-skills have one) and files the skill under the plugin:
  # `superpowers:systematic-debugging`.
  #
  # A manual skill is also marked, two ways because the agents disagree:
  # Claude Code, Cursor, Antigravity and Grok read
  # `disable-model-invocation: true` in the SKILL.md frontmatter; Codex
  # ignores that key and reads `policy.allow_implicit_invocation: false` in
  # agents/openai.yaml instead. Either one keeps the skill out of the list the
  # model sees.
  build = skill: pkgs.runCommand "skill-${skill.name}" { nativeBuildInputs = [ pkgs.yq-go ]; } (''
    cp -rL --no-preserve=mode ${skill.src}/${skill.subpath} $out
    yq --front-matter=extract -e '.name == "${skill.name}" and (.description | length > 0)' \
      "$out/SKILL.md" >/dev/null
  '' + lib.optionalString ((skill.invocation or "auto") == "manual") ''
    awk '
      NR == 1 && $0 != "---" { exit 1 }
      NR > 1 && !closed && /^disable-model-invocation:/ { next }
      NR > 1 && !closed && $0 == "---" { print "disable-model-invocation: true"; closed = 1 }
      { print }
      END { if (!closed) exit 1 }
    ' $out/SKILL.md > SKILL.md \
      || { echo "skill ${skill.name}: SKILL.md has no frontmatter block" >&2; exit 1; }
    mv SKILL.md $out/SKILL.md
    mkdir -p $out/agents
    touch $out/agents/openai.yaml
    yq -i '.policy.allow_implicit_invocation = false' $out/agents/openai.yaml
  '');

  skillFiles = lib.listToAttrs (lib.concatMap (skill:
    map (dir: lib.nameValuePair "${dir}/${skill.name}" { source = build skill; })
      (lib.concatMap (target: targets.${target}) (skill.for or (lib.attrNames targets)))
  ) skills);
in {
  home.file = skillFiles;
}
