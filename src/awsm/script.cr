require "./script/ast"
require "./script/parser"

# WAST (WebAssembly Script Test) parsing module.
#
# This module provides a native Crystal parser and AST representation for WAST
# files, which are used in the WebAssembly conformance test suite. WAST extends
# WAT with script-level commands for defining modules, invoking exported
# functions, reading globals, and asserting expected outcomes.
#
# ## Example
#
# ```
# source = <<-WAST
#   (module
#     (func (export "add") (param i32 i32) (result i32)
#       local.get 0
#       local.get 1
#       i32.add))
#   (assert_return (invoke "add" (i32.const 1) (i32.const 2)) (i32.const 3))
#   WAST
#
# script = Awsm::Script::Parser.parse(source)
# puts "Parsed #{script.commands.size} commands"
# ```
#
# ## Supported Commands
#
# - `(module ...)` - Regular WAT module
# - `(module binary "...")` - Binary module from hex string
# - `(module quote "...")` - Module from quoted WAT source
# - `(register "name")` - Register module exports under namespace
# - `(invoke "func" args...)` - Invoke function
# - `(get "global")` - Get global value
# - `(assert_return (action) expected...)` - Assert return values
# - `(assert_trap (action) "message")` - Assert trap with message
# - `(assert_invalid (module) "message")` - Assert module is invalid
# - `(assert_malformed (module) "message")` - Assert module is malformed
# - `(assert_uninstantiable (module) "message")` - Assert instantiation fails
# - `(assert_unlinkable (module) "message")` - Assert linking fails
# - `(assert_exhaustion (action) "message")` - Assert stack exhaustion
module Awsm::Script
end
