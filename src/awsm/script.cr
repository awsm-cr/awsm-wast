require "./script/values"
require "./script/commands"
require "./script/parser"

# Reads the scripts (WAST) that the WebAssembly testsuite is written in.
#
# ```
# script = Awsm::Script::Parser.parse(%[(assert_return (invoke "f") (i32.const 1))])
# script.commands.first.type # => "assert_return"
# ```
module Awsm::Script
end
