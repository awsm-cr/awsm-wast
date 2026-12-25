# Parses scripts for run.cr. Reads one request per line, SCRIPT and JSON
# separated by a tab. SCRIPT must parse to the commands `wasm-tools
# json-from-wast` found in it and wrote to JSON: same types, places, names,
# values and modules. Quoted and binary modules must be well-formed exactly
# if the script does not say otherwise.
#
# Prints a line for each problem. After each request, it prints `DONE`, the request, and
# how many commands it compared, separated by tabs.
require "../src/awsm-wast"
require "json"
include Awsm::Script

# Modules that differ because wasm-tools does not follow the specification: it
# adds a type for a signature although a recursion group of just that type
# exists. The tests expect the existing type to be used.
KNOWN_DIFFERENCES = {"type-rec.wast:45:1", "type-rec.wast:185:1", "type-rec.wast:197:1"}

# Encodes a module without its custom sections, which hold the names that only
# wasm-tools keeps.
def encoding(mod : Awsm::AST::Module) : Bytes
  mod.custom_sections.clear
  Awsm::Binary::Encoder.encode(mod)
end

def bits(text : String, size : Int32) : UInt64
  value = text.starts_with?('-') ? text.to_i64.unsafe_as(UInt64) : text.to_u64
  value & (UInt64::MAX >> (64 - size))
end

# Bits or kind of NaN of every lane, which scalars have one of.
def lanes(json : JSON::Any) : Array(UInt64 | NanKind)
  size = (json["lane_type"]? || json["type"]).as_s[1..].to_i
  texts = json["value"].as_a?.try(&.map(&.as_s)) || [json["value"].as_s]
  texts.map do |text|
    case text
    when "nan:canonical"  then NanKind::Canonical
    when "nan:arithmetic" then NanKind::Arithmetic
    else                       bits(text, size)
    end.as(UInt64 | NanKind)
  end
end

def same?(value : Numeric, json : JSON::Any) : Bool
  case bits = Numeric.bits(value.value)
  when UInt32 then json["type"].as_s == (value.value.kind.i32? ? "i32" : "f32") && lanes(json) == [bits.to_u64]
  when UInt64 then json["type"].as_s == (value.value.kind.i64? ? "i64" : "f64") && lanes(json) == [bits]
  when Awsm::Runtime::V128
    return false unless json["type"].as_s == "v128"
    size = json["lane_type"].as_s[1..].to_i
    lanes(json).each_with_index.all? do |lane, index|
      half, position = (index * size).divmod(64)
      (bits.u64(half) >> position) & (UInt64::MAX >> (64 - size)) == lane
    end
  else false
  end
end

def same?(value : FloatPattern, json : JSON::Any) : Bool
  json["type"].as_s == value.type.to_s && lanes(json) == value.lanes
end

def same?(value : HostReference, json : JSON::Any) : Bool
  json["type"].as_s == (value.external ? "externref" : "anyref") && json["value"].as_s == value.number.to_s
end

def same?(value : NullReference, json : JSON::Any) : Bool
  return json["type"].as_s == "refnull" unless type = value.heap_type.try(&.abstract_type)
  json["type"].as_s == type.shorthand && (json["value"]?.try(&.as_s) == "null" || type.bottom?)
end

def same?(value : ReferencePattern, json : JSON::Any) : Bool
  json["type"].as_s == value.type.shorthand && json["value"]?.nil?
end

def same?(value : Either, json : JSON::Any) : Bool
  json["type"].as_s == "either" && same_list?(value.alternatives, json["values"].as_a)
end

def same_list?(values, json : Array(JSON::Any)) : Bool
  values.size == json.size && values.zip(json).all? { |value, item| same?(value, item) }
end

def same?(action : Invoke, json : JSON::Any) : Bool
  json["type"].as_s == "invoke" && json["field"].as_s == action.name && json["module"]?.try(&.as_s) == action.instance &&
    same_list?(action.arguments, json["args"].as_a)
end

def same?(action : Get, json : JSON::Any) : Bool
  json["type"].as_s == "get" && json["field"].as_s == action.name && json["module"]?.try(&.as_s) == action.instance
end

def module_problem(command : ModuleCommand, malformed : Bool, file : String) : String?
  mod = command.decode
  return "accepted a malformed module" if malformed
  return unless file.ends_with?(".wasm")
  "module differs" unless encoding(mod) == encoding(Awsm::Binary::Parser.parse(File.open(file, &.getb_to_end)))
rescue error : Awsm::Error::Base
  "#{error.class}: #{error.message}" unless malformed
end

def problem(command : Command, json : JSON::Any, directory : String) : String?
  return "is #{command.type}, not #{json["type"]}" unless command.type == json["type"].as_s
  case command
  when ActionCommand
    return "action differs" unless same?(command.action, json["action"])
    return "message differs" if command.is_a?(AssertFailureCommand) && !command.kind.exception? && command.message != json["text"].as_s
    "expected results differ" if command.is_a?(AssertReturnCommand) && !same_list?(command.expected, json["expected"].as_a)
  when AssertModuleCommand
    return "message differs" unless command.message == json["text"].as_s
    target = command.target
    module_problem(target, command.kind.malformed?, File.join(directory, json["filename"].as_s)) if target.is_a?(ModuleCommand)
  when ModuleCommand
    return "name differs" unless command.name == json["name"]?.try(&.as_s)
    module_problem(command, false, File.join(directory, json["filename"].as_s))
  when InstanceCommand
    "names differ" unless command.name == json["instance"]?.try(&.as_s) && command.definition == json["module"]?.try(&.as_s)
  when RegisterCommand
    "names differ" unless command.namespace == json["as"].as_s && command.instance == json["name"]?.try(&.as_s)
  when ThreadCommand
    "names differ" unless command.name == json["name"].as_s && command.shared == json["shared_module"]?.try(&.as_s)
  when WaitCommand
    "names differ" unless command.thread == json["thread"].as_s
  end
end

# Compares *commands*, and those of the threads they start, with *expected*.
# Returns how many there were.
def compare(path : String, commands : Array(Command), expected : Array(JSON::Any), directory : String) : Int32
  puts "#{path}\t#{commands.size} commands instead of #{expected.size}" unless commands.size == expected.size
  total = commands.size
  commands.each_with_index do |command, index|
    break unless json = expected[index]?
    # wasm-tools reports the line of what an assertion is about, which can be
    # below that of the assertion, but not in the next command.
    lines = command.location.line..(commands[index + 1]?.try(&.location.line) || Int32::MAX)
    puts "#{path}:#{command.location}\tis on line #{json["line"]}" unless lines.includes?(json["line"].as_i)
    text = problem(command, json, directory)
    if KNOWN_DIFFERENCES.includes?("#{File.basename(path)}:#{command.location}")
      text = text == "module differs" ? nil : "is listed as a known difference, but #{text || "is the same"}"
    end
    puts "#{path}:#{command.location}\t#{text}" if text
    total += compare(path, command.commands, json["commands"].as_a, directory) if command.is_a?(ThreadCommand) && !text
  end
  total
end

STDIN.each_line do |line|
  path, json_path = line.split('\t')
  total = 0
  begin
    commands = Awsm::Script::Parser.parse_file(path).commands
    expected = JSON.parse(File.read(json_path))["commands"].as_a
    total = compare(path, commands, expected, File.dirname(json_path))
  rescue error
    puts "#{path}\t#{error.class}: #{error.message}"
  end
  puts "DONE\t#{line}\t#{total}"
end
