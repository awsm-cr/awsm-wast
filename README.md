# awsm-wast

[![CI](https://github.com/awsm-cr/awsm-wast/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-wast/actions/workflows/ci.yml)

WebAssembly spec test script (`.wast`) AST and parser in pure Crystal. Parses official WebAssembly specification test scripts — including inline, binary and quoted modules and assertion commands — without requiring external tools like `wast2json`.

## Features & Capabilities

- **Script commands (`Awsm::Script`)**:
  - `ModuleCommand` (text, `(module binary "...")`, `(module quote "...")` and `(module definition ...)`), `InstanceCommand` and `RegisterCommand`
  - `ActionCommand` with an `Invoke` or `Get`
  - `AssertReturnCommand`, `AssertFailureCommand` (`assert_trap`, `assert_exhaustion`, `assert_exception`) and `AssertModuleCommand` (`assert_malformed`, `assert_invalid`, `assert_unlinkable` and so on)
  - `ThreadCommand`, whose commands run at the same time as the ones that follow, and `WaitCommand`, from the testsuite of the threads proposal
- **Expected results**:
  - `Numeric` and `FloatPattern` (`nan:canonical` and `nan:arithmetic`, also in vector lanes) decide whether a runtime value matches; `NullReference`, `HostReference`, `ReferencePattern` and `Either` describe references and alternatives
- **Modules** are parsed by [`awsm-wat`](https://github.com/awsm-cr/awsm-wat). Binary and quoted ones, which may be malformed, are only decoded by `ModuleCommand#decode`

## Installation

Add `awsm-wast` to your `shard.yml`:

```yaml
dependencies:
  awsm-wast:
    github: awsm-cr/awsm-wast
    version: ~> 0.1.0
```

Run `shards install`.

## Usage

```crystal
require "awsm-wast"

wast = <<-WAST
(module
  (func (export "add") (param i32 i32) (result i32)
    (i32.add (local.get 0) (local.get 1))
  )
)
(assert_return (invoke "add" (i32.const 20) (i32.const 22)) (i32.const 42))
WAST

script = Awsm::Script::Parser.parse(wast)
script.commands.each do |cmd|
  case cmd
  when Awsm::Script::ModuleCommand
    puts "Module with #{cmd.ast_module.try(&.functions.size)} function(s)"
  when Awsm::Script::AssertReturnCommand
    puts "Assert return: #{cmd.action}"
  end
end
```

## Development & Testing

```bash
crystal spec
crystal tool format --check

# Compare every script of the official testsuite, and those with threads, with wasm-tools' reading of it
crystal build conformance/parse.cr -o parse && crystal run conformance/run.cr -- ./parse
```

## License

MIT — see [LICENSE](LICENSE).
