# frozen_string_literal: true

require_relative "test_helper"
require "mailmate/mcp"

# The MCP tools are thin adapters: each one turns its JSON arguments into an
# argv and runs the matching CLI in-process. The tests in test_mcp.rb check
# specific mappings against hand-written expectations with the CLI stubbed
# out, so a CLI flag renamed or removed would leave them green while every
# real call failed. This file closes that gap generically, for every tool
# and every property in its inputSchema:
#
#   1. the property is CONSUMED: changing its value changes what reaches
#      the CLI (argv or stdin), so no schema property is silently dropped;
#   2. every argv the adapter builds is accepted by the CLI's REAL parser.
#
# A new tool fails here until it is given a row in PARSERS (or, for a tool
# that only drives MailMate's UI and runs no CLI, in UI_ONLY).
class TestMcpContract < Minitest::Test
  S   = Mailmate::MCP
  CLI = Mailmate::CLI

  # mm-send / mm-draft hand everything but their own flags to emate, so
  # there is no parser of ours to run. Their own flags come from the code;
  # the emate flags the adapter may use are listed here, from `emate mailto
  # --help`.
  EMATE_FLAGS = %w[-f -t -c -b -s --header --send-now].freeze

  # Our own flags are peeled off by the code that really does it
  # (Send.extract_flags, which raises on a malformed parent flag); whatever
  # is left goes to emate, where every option-shaped token IS an option, so
  # each one must be a flag the adapter is allowed to use.
  send_check = lambda do |argv|
    begin
      rest, = CLI::Send.extract_flags(argv)
    rescue ArgumentError => e
      raise OptionParser::InvalidOption, e.message
    end
    unknown = rest.grep(Mailmate::MCP::OPTION_LIKE) - EMATE_FLAGS
    raise OptionParser::InvalidOption, unknown.join(" ") unless unknown.empty?
  end

  # tool => [the CLI module it must run, a lambda that parses an argv with
  # that CLI's real option parser and raises on anything it rejects].
  PARSERS = {
    "search"         => [CLI::Search,    ->(argv) { CLI::Search.build_parser({}).parse!(argv) }],
    "message"        => [CLI::Message,   ->(argv) { CLI::Message.parse_options(argv) }],
    "resolve_id"     => [CLI::Message,   ->(argv) { CLI::Message.parse_options(argv) }],
    "modify"         => [CLI::Modify,    ->(argv) { CLI::Modify.parse_options(argv) }],
    "verify"         => [CLI::Verify,    ->(argv) { CLI::Verify.build_parser({}).parse!(argv) }],
    "open"           => [CLI::Open,      ->(argv) { CLI::Open.parse_options(argv) }],
    "list_mailboxes" => [CLI::Mailboxes, ->(argv) { CLI::Mailboxes.parse_options(argv) }],
    "list_tags"      => [CLI::Tags,      ->(argv) { CLI::Tags.parse_options(argv) }],
    "send"           => [CLI::Send,      send_check],
    "draft"          => [CLI::Draft,     send_check],
    # Composes through `draft`; the old draft's lookup, the wait for the new
    # one and the UI steps are stubbed in `capture`.
    "revise_draft"   => [CLI::Draft,     send_check],
  }.freeze

  # Tools that drive MailMate's UI and run no CLI: the module and method each
  # must reach. `capture` stubs that method and records the arguments it was
  # handed in place of an argv, so the schema and consumption checks still
  # apply; there is no argv to parse.
  UI_ONLY = {
    "delete_draft" => [Mailmate::DraftReviser, :delete],
  }.freeze

  # What revise_draft finds on disk, keyed by the id asked for, so the id
  # visibly changes what reaches mm-draft (the old draft's To:).
  OLD_DRAFT = lambda do |path|
    { "from" => "me@example.com", "to" => "#{File.basename(path, ".eml")}@example.com",
      "cc" => "", "bcc" => "", "subject" => "old subject", "body" => "old body",
      "message_id" => "old@example.com", "in_reply_to" => "", "references" => "" }
  end
  FAKE_DRIVER = Object.new.tap { |d| d.define_singleton_method(:windows) { [] } }

  # Values the generic samples can't guess: strings the CLI validates.
  SAMPLE_OVERRIDES = {
    "search" => { "limit_by" => ["date:asc", "from"], "sort" => ["from", "subject:desc"] },
    "modify" => { "actions" => [["read"], ["flag"]] },
  }.freeze

  # A value of the wrong JSON type for each schema type. (A number is
  # deliberately accepted for a string, so a string's wrong type is a boolean.)
  WRONG_TYPE = {
    "string" => true, "boolean" => "true", "integer" => "3", "number" => "2.5",
    "array" => "not-an-array", "object" => "not-an-object",
  }.freeze

  # Properties that only take effect alongside another one.
  CONTEXT = {
    "send"  => { "quote" => { "reply_to" => "42" } },
    "draft" => { "quote" => { "reply_to" => "42" } },
  }.freeze

  def test_every_tool_has_a_contract_row
    assert_equal S::TOOLS.map { _1[:name] }.sort, (PARSERS.keys + UI_ONLY.keys).sort
  end

  S::TOOLS.each do |tool|
    name = tool[:name]
    props = tool[:inputSchema][:properties] || {}

    # 3. the schema is ENFORCED: an unknown key, a missing required key and a
    #    wrong-typed value are each rejected before the CLI runs.
    define_method("test_#{name}_rejects_arguments_its_schema_does_not_allow") do
      valid = args_with(name, tool, {})
      assert_nil capture(name, valid.merge("no_such_argument" => 1)), "#{name}: an unknown key must be rejected"
      Array(tool[:inputSchema][:required]).each do |req|
        assert_nil capture(name, valid.reject { |k, _| k == req.to_s }), "#{name}: missing #{req} must be rejected"
      end
      props.each do |prop, schema|
        wrong = WRONG_TYPE.fetch(schema[:type])
        assert_nil capture(name, valid.merge(prop.to_s => wrong)),
                   "#{name}: #{prop} (#{schema[:type]}) must reject #{wrong.inspect}"
      end
    end

    define_method("test_#{name}_runs_its_cli_and_its_argv_parses") do
      mod, parse = PARSERS[name] || UI_ONLY.fetch(name)
      props.each_key do |prop|
        values = samples(name, prop, props[prop])
        # A string that starts with a dash must reach the CLI as a value,
        # never as an option. (Properties with validated vocabularies keep
        # their own samples.)
        values += ["-dash"] if props[prop][:type] == "string" && !props[prop][:enum] && !SAMPLE_OVERRIDES.dig(name, prop.to_s)
        values.each do |value|
          args = args_with(name, tool, prop => value)
          assert_empty S.argument_problems(tool, args), "#{name}: the sample for #{prop} must itself be valid"
          seen = capture(name, args)
          next if seen.nil? # refused before reaching the CLI (e.g. no recipient)

          assert_equal mod, seen[:mod], "#{name} must run #{mod}"
          next if UI_ONLY.key?(name) # reached its method; no argv to parse

          begin
            parse.call(seen[:argv].dup)
          rescue OptionParser::ParseError => e
            flunk "#{name}(#{prop}: #{value.inspect}) built #{seen[:argv].inspect}, which #{mod} rejects: #{e.message}"
          end
        end
      end
    end

    props.each do |prop, schema|
      define_method("test_#{name}_consumes_#{prop}") do
        required = Array(tool[:inputSchema][:required]).include?(prop.to_s)
        values = samples(name, prop, schema)
        values = [:absent, *values] unless required
        seen = values.map do |v|
          args = args_with(name, tool, v == :absent ? {} : { prop => v })
          args.delete(prop.to_s) if v == :absent
          capture(name, args)&.values_at(:argv, :stdin)
        end
        assert seen.uniq.size > 1,
               "#{name}: no value of #{prop} changed the argv or stdin reaching the CLI " \
               "(tried #{values.inspect}); the property is silently dropped"
      end
    end
  end

  private

  # Two distinct sample values per property, by schema type.
  def samples(tool, prop, schema)
    override = SAMPLE_OVERRIDES.dig(tool, prop.to_s)
    return override if override
    return schema[:enum] if schema[:enum]

    case schema[:type]
    when "boolean" then [true, false]
    when "integer" then [3, 7]
    when "number"  then [2.5, 4.0]
    when "array"
      schema.dig(:items, :type) == "object" ? [[{ "eml_id" => 1 }], [{ "eml_id" => 2 }]] : [["/tmp/a.pdf"], ["/tmp/b.pdf"]]
    else ["sample-#{prop}", "other-#{prop}"]
    end
  end

  # Required properties filled with their first sample, plus a recipient for
  # the compose tools, plus any context the property needs, plus `extra`.
  def args_with(name, tool, extra)
    props = tool[:inputSchema][:properties]
    base = Array(tool[:inputSchema][:required]).to_h { |r| [r, samples(name, r, props[r.to_sym]).first] }
    base["to"] = "someone@example.com" if %w[send draft].include?(name)
    extra.each_key { |k| base.merge!(CONTEXT.dig(name, k.to_s) || {}) }
    base.merge(extra.transform_keys(&:to_s))
  end

  # What dispatch hands the CLI: the module, the argv, and stdin if piped.
  def capture(name, args)
    seen = nil
    fake = lambda do |mod, argv|
      seen = { mod: mod, argv: argv.dup, stdin: $stdin.is_a?(StringIO) ? $stdin.string : nil }
      { content: [{ type: "text", text: "" }], isError: false }
    end
    run = lambda do
      # `send` is opt-in on this fork; switch it on so its contract is checked.
      S.stub(:send_enabled?, true) { S.stub(:run_cli, fake) { S.dispatch(name, args) } }
    end
    if (ui = UI_ONLY[name])
      mod, meth = ui
      record = lambda do |a, **|
        seen = { mod: mod, argv: a.dup, stdin: nil }
        { content: [{ type: "text", text: "" }], isError: false }
      end
      mod.stub(meth, record) { run.call }
    elsif name == "revise_draft"
      r = Mailmate::DraftReviser
      locate = ->(id, _note) { [42, "/fake/Drafts.mailbox/Messages/#{id}.eml", nil] }
      r.stub(:locate_draft, locate) do
        r.stub(:read_fields, OLD_DRAFT) do
          r.stub(:draft_files, []) do
            r.stub(:wait_for_new_draft, nil) do
              Mailmate::AppleScriptDriver.stub(:new, FAKE_DRIVER) { run.call }
            end
          end
        end
      end
    else
      run.call
    end
    seen
  end
end
