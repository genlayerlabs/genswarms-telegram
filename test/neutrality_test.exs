defmodule Genswarms.Telegram.NeutralityTest do
  @moduledoc """
  Keeps the shipped package product-neutral.

  To guard against a new importer, add its names, callback prefixes, action
  names, paths and agent/persona/policy names to `@forbidden`. This file lives
  in `test/`, which is not scanned, so it may spell the terms out.

  If a product-specific reference must ship on purpose, add a
  `{relative_path, label, reason}` entry to `@allowlist`. Entries that no
  longer match anything fail the test, so the list stays small and current.
  """
  use ExUnit.Case, async: true

  @root Path.expand("..", __DIR__)
  @scan_patterns [
    "lib/**/*",
    "priv/**/*",
    "examples/**/*",
    "docs/**/*",
    "mix.exs",
    "README.md",
    "CHANGELOG.md",
    "swarmidx.json",
    "swarm-object.json",
    ".claude/skills/**/SKILL.md"
  ]

  # {label, regex}. Labels name the term in failure messages and allowlist entries.
  @forbidden [
    # Importer app / product names (`\b` lets the generic "Subzeroclaw" runtime through).
    {"wingston", ~r/\bwingston/i},
    {"rally", ~r/\brally\b/i},
    {"subzero", ~r/\bsubzero\b/i},
    {"micromarkets", ~r/\bmicro[ _-]?markets?\b/i},
    {"genmochi", ~r/\bgen_?mochi/i},
    # Importer callback-data prefixes ("mm:claim", "gg:del:42").
    {"mm: callback prefix", ~r/(?<=["'`])mm:(?=[a-z_])/},
    {"gg: callback prefix", ~r/(?<=["'`])gg:(?=[a-z_])/},
    # Importer-specific action names.
    {"treasury action", ~r/\btr(setup|view|list|claim|withdraw|payout|transfer|accept)\b/},
    {"evidence_start action", ~r/\bevidence_start\b/},
    # Importer agent / persona / policy names.
    {"group_guard object", ~r/\bgroup_?guard\b/i},
    {"operating-rules persona", ~r/\boperating-rules\b/i},
    # Hard-coded developer / importer workspace paths.
    {"home directory path", ~r{/(Users|home)/[A-Za-z0-9._-]+/}},
    {"conductor workspace path", ~r{conductor/workspaces/}}
  ]

  # {relative_path, label, reason}
  @allowlist []

  test "shipped package files contain no importer-specific references" do
    hits = scan()

    {allowed, failures} =
      Enum.split_with(hits, fn {path, _line, label, _term, _text} -> allowed?(path, label) end)

    assert failures == [],
           "Importer-specific references found in shipped files " <>
             "(remove them, or add an explicit @allowlist entry):\n" <>
             Enum.map_join(failures, "\n", fn {path, line, label, term, text} ->
               "#{path}:#{line}: [#{label}] matched #{inspect(term)}: #{text}"
             end)

    stale =
      Enum.reject(@allowlist, fn {path, label, _reason} ->
        Enum.any?(allowed, &match?({^path, _, ^label, _, _}, &1))
      end)

    assert stale == [], "Stale @allowlist entries (nothing matches): #{inspect(stale)}"
  end

  test "forbidden patterns catch importer terms and let generic text through" do
    for text <- [
          "Wingston says hi",
          "a rally bot",
          "SubZero",
          "Micro Markets",
          "micromarkets",
          "genmochi prod",
          ~s(callback_data: "mm:claim"),
          ~s(callback_data: "gg:del:1"),
          "mm:trsetup",
          "evidence_start",
          "GroupGuard",
          "skills/wingston-operating-rules.md",
          "/Users/alice/app",
          "/home/deploy/app",
          "~/conductor/workspaces/foo"
        ] do
      assert matching_labels(text) != [], "expected #{inspect(text)} to be forbidden"
    end

    for text <- [
          "Subzeroclaw runtime",
          "rallying point",
          "HH:mm:ss",
          ~s("tg:123:0"),
          "transfer ownership",
          "trial"
        ] do
      assert matching_labels(text) == [], "expected #{inspect(text)} to be allowed"
    end
  end

  test "scan covers shipped swarm metadata and the importer skill guide" do
    scanned = Enum.map(scanned_files(), &Path.relative_to(&1, @root))

    for path <- [
          "swarmidx.json",
          "swarm-object.json",
          ".claude/skills/genswarms-telegram-use/SKILL.md"
        ] do
      assert path in scanned, "expected #{path} to be scanned"
    end
  end

  defp scanned_files do
    @scan_patterns
    |> Enum.flat_map(&Path.wildcard(Path.join(@root, &1)))
    |> Enum.uniq()
    |> Enum.reject(&File.dir?/1)
  end

  defp scan do
    scanned_files()
    |> Enum.flat_map(fn path ->
      rel_path = Path.relative_to(path, @root)

      path
      |> File.stream!([], :line)
      |> Stream.with_index(1)
      |> Enum.flat_map(fn {line, line_number} ->
        for {label, term} <- matching_labels(line),
            do: {rel_path, line_number, label, term, String.trim(line)}
      end)
    end)
  end

  defp matching_labels(text) do
    for {label, regex} <- @forbidden,
        [term | _] <- [Regex.run(regex, text)],
        do: {label, term}
  end

  defp allowed?(path, label), do: Enum.any?(@allowlist, &match?({^path, ^label, _}, &1))
end
