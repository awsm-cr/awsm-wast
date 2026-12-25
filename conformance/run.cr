# Checks the script parser with the official WebAssembly testsuite, and the scripts with
# threads of the threads proposal.
#
#     crystal build --release conformance/parse.cr -o parse
#     crystal run conformance/run.cr -- ./parse
#
# Every script must parse, and to the same commands, values and modules that `wasm-tools
# json-from-wast` finds in it. There is no list of known failures.
#
# Needs `wasm-tools` on PATH (or WASM_TOOLS).
require "awsm-ast/conformance/testsuite"

# The commands of *script*, and of the threads that they start.
def count(commands : Array(JSON::Any)) : Int32
  commands.sum { |command| 1 + (command["commands"]?.try { |inner| count(inner.as_a) } || 0) }
end

Testsuite.main("run", "parse.cr", __DIR__) do |checker, tools, work, jobs|
  scripts = {Testsuite::CORE, Testsuite::THREADS}.flat_map { |source| Testsuite.scripts(work, tools, jobs, source) }
  problems, compared = Testsuite.ask(checker, scripts.map { |script| "#{script.path}\t#{script.json}" })
  counts = scripts.map { |script| count(script.commands) }
  scripts.zip(counts, compared) do |script, wanted, found|
    problems << "#{script.path}\tonly #{found} of #{wanted} commands were compared" unless found == wanted.to_s
  end if compared.size == scripts.size
  {problems, "#{scripts.size} scripts with #{counts.sum} commands"}
end
