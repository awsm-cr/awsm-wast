# awsm-wast

> [!WARNING]
> **Experimental.** It does **not** yet pass the full WebAssembly 3.0 testsuite. Progress is tracked by the [conformance suite](https://github.com/awsm-cr/awsm/tree/main/conformance).

[![CI](https://github.com/awsm-cr/awsm-wast/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-wast/actions/workflows/ci.yml)

WebAssembly spec test script (`.wast`) AST and parser in pure Crystal. Parses official WebAssembly specification test scripts — including folded s-expressions, inline/binary/quoted modules, and assertion commands — without requiring external tools like `wast2json`.

## Features & Capabilities

- **Full WAST Script Commands (`Awsm::Script::AST`)**:
  - `ModuleCommand` (inline WAT modules, `(module binary "...")`, and `(module quote "...")`)
  - `RegisterCommand` (`(register "name" $mod)`)
  - `InvokeAction` & `GetAction`
  - `AssertReturnCommand` (including `nan:canonical`, `nan:arithmetic`, `v128`, and reference expected values)
  - `AssertTrapCommand`, `AssertExhaustionCommand`, `AssertInvalidCommand`, `AssertMalformedCommand`, `AssertUnlinkableCommand`, `AssertUninstantiableCommand`
- **Folded S-Expression Unfolding**:
  - Automatically unfolds arbitrarily nested s-expression instructions (e.g., `(i32.add (local.get $x) (i32.const 1))`, `(if (result i32) ... (then ...) (else ...))`) into flat `AST::Instruction` sequences
- **Exact Spec Float & SIMD Constants**:
  - Handles hex floats, `nan:canonical`, `nan:arithmetic`, and `v128.const` lane literals (`i8x16`, `i16x8`, `i32x4`, `i64x2`, `f32x4`, `f64x2`)

## Installation

Add `awsm-wast` to your `shard.yml`:

```yaml
dependencies:
  awsm-wast:
    github: awsm-cr/awsm-wast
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
```

## License

MIT — see [LICENSE](LICENSE).
