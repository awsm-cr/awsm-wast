# awsm-wast

[![CI](https://github.com/awsm-cr/awsm-wast/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-wast/actions/workflows/ci.yml)

WebAssembly spec test script (`.wast`) AST and parser for Crystal, supporting inline modules, binary/quoted modules, folded s-expressions, and all spec assertion commands (`assert_return`, `assert_trap`, `assert_invalid`, `assert_malformed`, `assert_exhaustion`).

Part of the [`awsm-cr`](https://github.com/awsm-cr) ecosystem.

## Installation

```yaml
dependencies:
  awsm-wast:
    github: awsm-cr/awsm-wast
```

## Usage

```crystal
require "awsm-wast"

script = Awsm::Script::Parser.parse(File.read("i32.wast"))
puts "Parsed #{script.commands.size} WAST commands"
```

## License

MIT — see [LICENSE](LICENSE).
