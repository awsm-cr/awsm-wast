require "awsm-ast"

# AST types representing parsed WAST (WebAssembly Script Test) scripts,
# commands, actions, values, and source locations.
#
# ```
# script = Awsm::Script::Parser.parse("(invoke \"run\" (i32.const 42))")
# cmd = script.commands.first.as(Awsm::Script::ActionCommand)
# cmd.action.as(Awsm::Script::InvokeAction).function_name # => "run"
# ```
module Awsm::Script
  # Source location within a WAST file, used for error reporting and diagnostics.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new("test.wast", 10, 5)
  # loc.to_s # => "test.wast:10:5"
  # ```
  record SourceLocation, file : String?, line : Int32, column : Int32 do
    # Formats the source location as `file:line:column` (or `line:column` when
    # `file` is `nil`) and writes it to `io`.
    #
    # - `io`: The `IO` stream to write the formatted location to.
    # - Returns: `nil`.
    def to_s(io : IO) : Nil
      if f = file
        io << f << ":"
      end
      io << line << ":" << column
    end
  end

  # NaN matching pattern used for floating-point assertions in WAST scripts.
  #
  # Distinguishes between canonical NaN (`nan:canonical`) and any arithmetic
  # NaN (`nan:arithmetic`).
  #
  # ```
  # expected = Awsm::Script::ScriptValue.f32_nan(Awsm::Script::NanPattern::Canonical)
  # expected.nan_pattern # => Awsm::Script::NanPattern::Canonical
  # ```
  enum NanPattern
    Canonical  # nan:canonical - must be a canonical NaN
    Arithmetic # nan:arithmetic - any arithmetic NaN
  end

  # Represents a value literal in a WAST script, used for invocation arguments
  # and expected assertion results (including NaN patterns, SIMD vectors,
  # references, and `either` alternatives).
  #
  # ```
  # val = Awsm::Script::ScriptValue.i32(42)
  # val.kind      # => Awsm::Script::ScriptValue::Kind::I32
  # val.i32_value # => 42
  # val.to_s      # => "i32(42)"
  # ```
  struct ScriptValue
    # Discriminator identifying the WebAssembly value category held by a
    # `ScriptValue`.
    #
    # ```
    # val = Awsm::Script::ScriptValue.i64(100_i64)
    # val.kind == Awsm::Script::ScriptValue::Kind::I64 # => true
    # ```
    enum Kind
      I32
      I64
      F32
      F64
      V128
      FuncRef
      ExternRef
      Either
    end

    getter kind : Kind
    getter i32_value : Int32?
    getter i64_value : Int64?
    getter f32_bits : UInt32? # Store as bits to preserve NaN patterns
    getter f64_bits : UInt64? # Store as bits to preserve NaN patterns
    getter v128_value : Runtime::V128?
    getter v128_shape : String?                 # e.g., "f32x4", "f64x2" for NaN pattern matching
    getter v128_nan_lanes : Array(NanPattern?)? # Per-lane NaN patterns for f32x4/f64x2
    getter alternatives : Array(ScriptValue)?   # For (either ...) relaxed-simd assertions
    getter is_null : Bool
    getter func_index : UInt32?      # For non-null funcref
    getter nan_pattern : NanPattern? # For float NaN patterns

    # Creates a new `ScriptValue` with the given `kind` and optional payload fields.
    #
    # Prefer the typed factory methods (such as `.i32`, `.f32_nan`, `.v128`) over
    # calling `.new` directly.
    #
    # - `kind`: The `Kind` of value being represented.
    # - `i32_value`: Signed 32-bit integer value (for `Kind::I32`).
    # - `i64_value`: Signed 64-bit integer value (for `Kind::I64`).
    # - `f32_bits`: Raw IEEE 754 `UInt32` bit pattern (for `Kind::F32`).
    # - `f64_bits`: Raw IEEE 754 `UInt64` bit pattern (for `Kind::F64`).
    # - `v128_value`: 128-bit SIMD vector value (for `Kind::V128`).
    # - `v128_shape`: Optional lane shape (e.g. `"f32x4"`, `"f64x2"`) for NaN matching.
    # - `v128_nan_lanes`: Optional per-lane `NanPattern` expectations for SIMD floats.
    # - `alternatives`: Candidate `ScriptValue`s for `(either ...)` assertions.
    # - `is_null`: Whether a `FuncRef` or `ExternRef` is null.
    # - `func_index`: Non-null reference index for `FuncRef` or `ExternRef`.
    # - `nan_pattern`: Optional `NanPattern` for `Kind::F32` or `Kind::F64`.
    def initialize(@kind : Kind, @i32_value = nil, @i64_value = nil,
                   @f32_bits = nil, @f64_bits = nil,
                   @v128_value = nil, @v128_shape = nil, @v128_nan_lanes = nil,
                   @alternatives = nil,
                   @is_null = false, @func_index = nil, @nan_pattern = nil)
    end

    # Creates a `ScriptValue` holding a 32-bit integer (`i32.const`).
    #
    # - `value`: The `Int32` value.
    # - Returns: A `ScriptValue` with `kind == Kind::I32`.
    def self.i32(value : Int32) : ScriptValue
      new(Kind::I32, i32_value: value)
    end

    # Creates a `ScriptValue` holding a 64-bit integer (`i64.const`).
    #
    # - `value`: The `Int64` value.
    # - Returns: A `ScriptValue` with `kind == Kind::I64`.
    def self.i64(value : Int64) : ScriptValue
      new(Kind::I64, i64_value: value)
    end

    # Creates a `ScriptValue` holding a 32-bit floating-point number (`f32.const`).
    #
    # - `value`: The `Float32` value, stored as raw IEEE 754 bits.
    # - Returns: A `ScriptValue` with `kind == Kind::F32`.
    def self.f32(value : Float32) : ScriptValue
      new(Kind::F32, f32_bits: value.unsafe_as(UInt32))
    end

    # Creates a `ScriptValue` holding a 32-bit float from its raw IEEE 754 bit pattern.
    #
    # - `bits`: The raw `UInt32` representation (preserving exact NaN payloads).
    # - Returns: A `ScriptValue` with `kind == Kind::F32`.
    def self.f32_bits(bits : UInt32) : ScriptValue
      new(Kind::F32, f32_bits: bits)
    end

    # Creates a `ScriptValue` expecting a 32-bit float matching a NaN pattern.
    #
    # - `pattern`: The `NanPattern` (`Canonical` or `Arithmetic`) to match against.
    # - Returns: A `ScriptValue` with `kind == Kind::F32` and `nan_pattern` set.
    def self.f32_nan(pattern : NanPattern) : ScriptValue
      new(Kind::F32, f32_bits: Float32::NAN.unsafe_as(UInt32), nan_pattern: pattern)
    end

    # Creates a `ScriptValue` holding a 64-bit floating-point number (`f64.const`).
    #
    # - `value`: The `Float64` value, stored as raw IEEE 754 bits.
    # - Returns: A `ScriptValue` with `kind == Kind::F64`.
    def self.f64(value : Float64) : ScriptValue
      new(Kind::F64, f64_bits: value.unsafe_as(UInt64))
    end

    # Creates a `ScriptValue` holding a 64-bit float from its raw IEEE 754 bit pattern.
    #
    # - `bits`: The raw `UInt64` representation (preserving exact NaN payloads).
    # - Returns: A `ScriptValue` with `kind == Kind::F64`.
    def self.f64_bits(bits : UInt64) : ScriptValue
      new(Kind::F64, f64_bits: bits)
    end

    # Creates a `ScriptValue` expecting a 64-bit float matching a NaN pattern.
    #
    # - `pattern`: The `NanPattern` (`Canonical` or `Arithmetic`) to match against.
    # - Returns: A `ScriptValue` with `kind == Kind::F64` and `nan_pattern` set.
    def self.f64_nan(pattern : NanPattern) : ScriptValue
      new(Kind::F64, f64_bits: Float64::NAN.unsafe_as(UInt64), nan_pattern: pattern)
    end

    # Creates a `ScriptValue` holding a 128-bit SIMD vector (`v128.const`).
    #
    # - `value`: The `Runtime::V128` vector value.
    # - `shape`: Optional lane shape (`"f32x4"` or `"f64x2"`) when per-lane NaN matching is used.
    # - `nan_lanes`: Optional array of per-lane `NanPattern?` expectations.
    # - Returns: A `ScriptValue` with `kind == Kind::V128`.
    def self.v128(value : Runtime::V128, shape : String? = nil, nan_lanes : Array(NanPattern?)? = nil) : ScriptValue
      new(Kind::V128, v128_value: value, v128_shape: shape, v128_nan_lanes: nan_lanes)
    end

    # Creates a `ScriptValue` matching any one of several alternative expected values
    # (used for `(either ...)` in relaxed-SIMD assertions).
    #
    # - `alternatives`: Candidate `ScriptValue` instances, any of which satisfies `#matches?`.
    # - Returns: A `ScriptValue` with `kind == Kind::Either`.
    def self.either(alternatives : Array(ScriptValue)) : ScriptValue
      new(Kind::Either, alternatives: alternatives)
    end

    # Creates a null function reference (`ref.null func`).
    #
    # - Returns: A `ScriptValue` with `kind == Kind::FuncRef` and `is_null == true`.
    def self.func_ref_null : ScriptValue
      new(Kind::FuncRef, is_null: true)
    end

    # Creates a non-null function reference (`ref.func index`).
    #
    # - `index`: The function index in the module.
    # - Returns: A `ScriptValue` with `kind == Kind::FuncRef` and `func_index == index`.
    def self.func_ref(index : UInt32) : ScriptValue
      new(Kind::FuncRef, is_null: false, func_index: index)
    end

    # Creates a null external reference (`ref.null extern`).
    #
    # - Returns: A `ScriptValue` with `kind == Kind::ExternRef` and `is_null == true`.
    def self.extern_ref_null : ScriptValue
      new(Kind::ExternRef, is_null: true)
    end

    # Creates a non-null external reference (`ref.extern index`).
    #
    # - `index`: The host external reference index.
    # - Returns: A `ScriptValue` with `kind == Kind::ExternRef` and `func_index == index`.
    def self.extern_ref(index : UInt32) : ScriptValue
      new(Kind::ExternRef, is_null: false, func_index: index)
    end

    # Converts this `ScriptValue` into a `Runtime::Value` suitable for passing
    # as an argument to WebAssembly function execution.
    #
    # Raises if the value kind cannot be converted directly (e.g. `Kind::Either`).
    #
    # - Returns: The corresponding `Runtime::Value`.
    #
    # ```
    # script_val = Awsm::Script::ScriptValue.i32(7)
    # runtime_val = script_val.to_runtime_value
    # runtime_val.as_i32 # => 7
    # ```
    def to_runtime_value : Runtime::Value
      case @kind
      when .i32?
        Runtime::Value.i32(@i32_value.not_nil!)
      when .i64?
        Runtime::Value.i64(@i64_value.not_nil!)
      when .f32?
        Runtime::Value.f32(@f32_bits.not_nil!.unsafe_as(Float32))
      when .f64?
        Runtime::Value.f64(@f64_bits.not_nil!.unsafe_as(Float64))
      when .v128?
        Runtime::Value.v128(@v128_value.not_nil!)
      when .func_ref?
        Runtime::Value.func_ref(@is_null ? nil : @func_index)
      when .extern_ref?
        Runtime::Value.extern_ref(@is_null ? nil : @func_index)
      else
        raise "Unknown value kind: #{@kind}"
      end
    end

    # Checks whether an `actual` runtime value satisfies this expected `ScriptValue`.
    #
    # Handles exact bit-pattern equality for floats, `NanPattern` matching
    # (`nan:canonical` and `nan:arithmetic`), per-lane SIMD NaN matching,
    # reference equality, and `(either ...)` disjunctions.
    #
    # - `actual`: The `Runtime::Value` produced by executing a WAST action.
    # - Returns: `true` if `actual` matches this expected value, `false` otherwise.
    #
    # ```
    # expected = Awsm::Script::ScriptValue.i32(3)
    # expected.matches?(Awsm::Runtime::Value.i32(3)) # => true
    # ```
    def matches?(actual : Runtime::Value) : Bool
      case @kind
      when .i32?
        actual.i32? && actual.as_i32 == @i32_value.not_nil!
      when .i64?
        actual.i64? && actual.as_i64 == @i64_value.not_nil!
      when .f32?
        return false unless actual.f32?
        expected_bits = @f32_bits.not_nil!
        actual_bits = actual.as_f32.unsafe_as(UInt32)

        if np = @nan_pattern
          # Check NaN pattern
          actual_f32 = actual.as_f32
          return false unless actual_f32.nan?

          case np
          when .canonical?
            # Canonical NaN: sign bit can vary, but payload must be canonical
            # For f32: exponent = 0xFF, mantissa = 0x400000 (quiet NaN, no payload)
            (actual_bits & 0x7FFFFFFF_u32) == 0x7FC00000_u32
          when .arithmetic?
            # Arithmetic NaN: any NaN with quiet bit set
            (actual_bits & 0x7FC00000_u32) == 0x7FC00000_u32
          else
            false
          end
        else
          expected_bits == actual_bits
        end
      when .f64?
        return false unless actual.f64?
        expected_bits = @f64_bits.not_nil!
        actual_bits = actual.as_f64.unsafe_as(UInt64)

        if np = @nan_pattern
          actual_f64 = actual.as_f64
          return false unless actual_f64.nan?

          case np
          when .canonical?
            # Canonical NaN for f64
            (actual_bits & 0x7FFFFFFFFFFFFFFF_u64) == 0x7FF8000000000000_u64
          when .arithmetic?
            # Arithmetic NaN: any NaN with quiet bit set
            (actual_bits & 0x7FF8000000000000_u64) == 0x7FF8000000000000_u64
          else
            false
          end
        else
          expected_bits == actual_bits
        end
      when .v128?
        return false unless actual.v128?
        expected_v = @v128_value.not_nil!
        actual_v = actual.as_v128
        if nan_lanes = @v128_nan_lanes
          case @v128_shape
          when "f32x4"
            4.times do |i|
              actual_bits = actual_v.u32(i)
              if np = nan_lanes[i]
                return false unless actual_v.f32(i).nan?
                case np
                when .canonical?
                  return false unless (actual_bits & 0x7FFF_FFFF_u32) == 0x7FC0_0000_u32
                when .arithmetic?
                  return false unless (actual_bits & 0x7FC0_0000_u32) == 0x7FC0_0000_u32
                end
              else
                return false unless actual_bits == expected_v.u32(i)
              end
            end
            true
          when "f64x2"
            2.times do |i|
              actual_bits = actual_v.u64(i)
              if np = nan_lanes[i]
                return false unless actual_v.f64(i).nan?
                case np
                when .canonical?
                  return false unless (actual_bits & 0x7FFF_FFFF_FFFF_FFFF_u64) == 0x7FF8_0000_0000_0000_u64
                when .arithmetic?
                  return false unless (actual_bits & 0x7FF8_0000_0000_0000_u64) == 0x7FF8_0000_0000_0000_u64
                end
              else
                return false unless actual_bits == expected_v.u64(i)
              end
            end
            true
          else
            expected_v == actual_v
          end
        else
          expected_v == actual_v
        end
      when .func_ref?
        return false unless actual.func_ref?
        if @is_null
          actual.as_func_ref.nil?
        else
          actual.as_func_ref == @func_index
        end
      when .either?
        @alternatives.not_nil!.any?(&.matches?(actual))
      when .extern_ref?
        return false unless actual.extern_ref?
        if @is_null
          actual.as_extern_ref.nil?
        else
          actual.as_extern_ref == @func_index
        end
      else
        false
      end
    end

    # Writes a human-readable representation of this `ScriptValue` to `io`.
    #
    # - `io`: The `IO` stream to write to.
    # - Returns: `nil`.
    def to_s(io : IO) : Nil
      case @kind
      when .i32?
        io << "i32(" << @i32_value << ")"
      when .i64?
        io << "i64(" << @i64_value << ")"
      when .f32?
        if np = @nan_pattern
          io << "f32(nan:" << np << ")"
        else
          io << "f32(" << @f32_bits.not_nil!.unsafe_as(Float32) << ")"
        end
      when .f64?
        if np = @nan_pattern
          io << "f64(nan:" << np << ")"
        else
          io << "f64(" << @f64_bits.not_nil!.unsafe_as(Float64) << ")"
        end
      when .v128?
        @v128_value.not_nil!.to_s(io)
      when .func_ref?
        if @is_null
          io << "funcref(null)"
        else
          io << "funcref(" << @func_index << ")"
        end
      when .extern_ref?
        if @is_null
          io << "externref(null)"
        else
          io << "externref(" << @func_index << ")"
        end
      end
    end
  end

  # Base class for WAST script actions (`invoke` and `get`).
  #
  # Actions can be executed standalone via `ActionCommand` or inside assertion
  # commands such as `AssertReturnCommand` and `AssertTrapCommand`.
  #
  # ```
  # action = Awsm::Script::InvokeAction.new(nil, "add", [
  #   Awsm::Script::ScriptValue.i32(1),
  #   Awsm::Script::ScriptValue.i32(2),
  # ])
  # action.is_a?(Awsm::Script::Action) # => true
  # ```
  abstract class Action
    getter module_name : String? # Optional $module reference

    # Initializes the action with an optional target `module_name`.
    #
    # - `module_name`: Optional `$name` identifier referencing a named module, or `nil` for the most recent module.
    def initialize(@module_name)
    end
  end

  # Action that invokes an exported WebAssembly function with arguments:
  # `(invoke $module? "func" args...)`.
  #
  # ```
  # action = Awsm::Script::InvokeAction.new(nil, "add", [
  #   Awsm::Script::ScriptValue.i32(2),
  #   Awsm::Script::ScriptValue.i32(3),
  # ])
  # action.function_name # => "add"
  # ```
  class InvokeAction < Action
    getter function_name : String
    getter args : Array(ScriptValue)

    # Creates a new `InvokeAction`.
    #
    # - `module_name`: Optional `$module` identifier, or `nil` to target the last defined module.
    # - `function_name`: Name of the exported function to invoke.
    # - `args`: Array of `ScriptValue` arguments to pass to the function.
    def initialize(module_name : String?, @function_name : String, @args : Array(ScriptValue))
      super(module_name)
    end
  end

  # Action that reads an exported WebAssembly global: `(get $module? "global")`.
  #
  # ```
  # action = Awsm::Script::GetAction.new(nil, "counter")
  # action.global_name # => "counter"
  # ```
  class GetAction < Action
    getter global_name : String

    # Creates a new `GetAction`.
    #
    # - `module_name`: Optional `$module` identifier, or `nil` to target the last defined module.
    # - `global_name`: Name of the exported global to read.
    def initialize(module_name : String?, @global_name : String)
      super(module_name)
    end
  end

  # Encoding form of a module definition in a WAST script.
  #
  # ```
  # kind = Awsm::Script::ModuleType::Wat
  # kind.wat? # => true
  # ```
  enum ModuleType
    Wat    # Regular (module ...)
    Binary # (module binary "...")
    Quote  # (module quote "...")
  end

  # Top-level container representing a parsed WAST script and its ordered list
  # of commands.
  #
  # ```
  # script = Awsm::Script::Script.new("example.wast")
  # script.source_filename # => "example.wast"
  # script.commands.size   # => 0
  # ```
  class Script
    getter source_filename : String?
    getter commands : Array(Command)

    # Creates a new `Script`.
    #
    # - `source_filename`: Optional path or name of the WAST source file.
    # - `commands`: Ordered array of parsed `Command` instances (defaults to empty).
    def initialize(@source_filename : String?, @commands : Array(Command) = [] of Command)
    end
  end

  # Abstract base class for all top-level WAST script commands.
  #
  # Every command carries a `SourceLocation` indicating where it appeared in
  # the source script.
  #
  # ```
  # script = Awsm::Script::Parser.parse("(register \"env\")")
  # cmd = script.commands.first
  # cmd.is_a?(Awsm::Script::Command) # => true
  # cmd.location.line                # => 1
  # ```
  abstract class Command
    getter location : SourceLocation

    # Initializes the command with its source `location`.
    #
    # - `location`: The `SourceLocation` where this command starts in the WAST source.
    def initialize(@location : SourceLocation)
    end
  end

  # Command defining a WebAssembly module in WAT, binary, or quoted WAT form:
  # `(module $name? ...)`, `(module $name? binary "...")`, or `(module $name? quote "...")`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # cmd = Awsm::Script::ModuleCommand.new(loc, "$m", Awsm::Script::ModuleType::Quote, quoted_source: "(module)")
  # cmd.module_type # => Awsm::Script::ModuleType::Quote
  # ```
  class ModuleCommand < Command
    getter name : String? # Optional $name
    getter module_type : ModuleType
    getter ast_module : AST::Module? # Parsed module (for WAT type)
    getter binary_data : Bytes?      # Raw bytes (for Binary type)
    getter quoted_source : String?   # WAT source string (for Quote type)

    # Creates a new `ModuleCommand`.
    #
    # - `location`: Source location of the command.
    # - `name`: Optional `$name` identifier for referencing this module in later commands.
    # - `module_type`: Whether the module is `ModuleType::Wat`, `ModuleType::Binary`, or `ModuleType::Quote`.
    # - `ast_module`: Parsed `AST::Module` when `module_type` is `ModuleType::Wat`.
    # - `binary_data`: Raw WebAssembly bytes when `module_type` is `ModuleType::Binary`.
    # - `quoted_source`: Raw WAT source string when `module_type` is `ModuleType::Quote`.
    def initialize(location : SourceLocation, @name : String?, @module_type : ModuleType,
                   @ast_module : AST::Module? = nil, @binary_data : Bytes? = nil, @quoted_source : String? = nil)
      super(location)
    end
  end

  # Command registering a module's exports under an importable namespace:
  # `(register "name" $module?)`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # cmd = Awsm::Script::RegisterCommand.new(loc, "spectest", "$m")
  # cmd.namespace # => "spectest"
  # ```
  class RegisterCommand < Command
    getter namespace : String    # The name to register as
    getter module_name : String? # Optional $module reference

    # Creates a new `RegisterCommand`.
    #
    # - `location`: Source location of the command.
    # - `namespace`: The import namespace name to register the module under.
    # - `module_name`: Optional `$module` identifier, or `nil` for the most recent module.
    def initialize(location : SourceLocation, @namespace : String, @module_name : String? = nil)
      super(location)
    end
  end

  # Command executing a standalone action (`invoke` or `get`) without an assertion.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # action = Awsm::Script::InvokeAction.new(nil, "init", [] of Awsm::Script::ScriptValue)
  # cmd = Awsm::Script::ActionCommand.new(loc, action)
  # cmd.action # => action
  # ```
  class ActionCommand < Command
    getter action : Action

    # Creates a new `ActionCommand`.
    #
    # - `location`: Source location of the command.
    # - `action`: The `Action` (`InvokeAction` or `GetAction`) to execute.
    def initialize(location : SourceLocation, @action : Action)
      super(location)
    end
  end

  # Command asserting that an action returns the expected values:
  # `(assert_return (action) expected...)`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # action = Awsm::Script::InvokeAction.new(nil, "id", [Awsm::Script::ScriptValue.i32(5)])
  # cmd = Awsm::Script::AssertReturnCommand.new(loc, action, [Awsm::Script::ScriptValue.i32(5)])
  # cmd.expected.size # => 1
  # ```
  class AssertReturnCommand < Command
    getter action : Action
    getter expected : Array(ScriptValue)

    # Creates a new `AssertReturnCommand`.
    #
    # - `location`: Source location of the command.
    # - `action`: The `Action` to execute.
    # - `expected`: Array of expected `ScriptValue` results.
    def initialize(location : SourceLocation, @action : Action, @expected : Array(ScriptValue))
      super(location)
    end
  end

  # Command asserting that executing an action or instantiating a module traps
  # with an expected failure message:
  # `(assert_trap (action) "message")` or `(assert_trap (module ...) "message")`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # action = Awsm::Script::InvokeAction.new(nil, "div", [Awsm::Script::ScriptValue.i32(1), Awsm::Script::ScriptValue.i32(0)])
  # cmd = Awsm::Script::AssertTrapCommand.new(loc, action, "integer divide by zero")
  # cmd.message # => "integer divide by zero"
  # ```
  class AssertTrapCommand < Command
    getter action : Action
    getter message : String

    # Creates an `AssertTrapCommand` for an action that is expected to trap.
    #
    # - `location`: Source location of the command.
    # - `action`: The `Action` expected to trap.
    # - `message`: Expected trap failure message.
    def initialize(location : SourceLocation, @action : Action, @message : String)
      super(location)
    end

    # Also support trap assertion for module instantiation
    getter? module_command : ModuleCommand?

    # Creates an `AssertTrapCommand` for a module whose instantiation is expected to trap.
    #
    # - `location`: Source location of the command.
    # - `module_command`: The `ModuleCommand` whose instantiation should trap.
    # - `message`: Expected trap failure message.
    def initialize(location : SourceLocation, @module_command : ModuleCommand, @message : String)
      super(location)
      @action = InvokeAction.new(nil, "", [] of ScriptValue) # Dummy action
    end
  end

  # Command asserting that a module fails WebAssembly validation:
  # `(assert_invalid (module ...) "message")`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # mod = Awsm::Script::ModuleCommand.new(loc, nil, Awsm::Script::ModuleType::Quote, quoted_source: "(module)")
  # cmd = Awsm::Script::AssertInvalidCommand.new(loc, mod, "type mismatch")
  # cmd.message # => "type mismatch"
  # ```
  class AssertInvalidCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    # Creates a new `AssertInvalidCommand`.
    #
    # - `location`: Source location of the command.
    # - `module_cmd`: The `ModuleCommand` expected to fail validation.
    # - `message`: Expected validation error message.
    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Command asserting that a module cannot be decoded or parsed:
  # `(assert_malformed (module ...) "message")`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # mod = Awsm::Script::ModuleCommand.new(loc, nil, Awsm::Script::ModuleType::Binary, binary_data: Bytes[0x00])
  # cmd = Awsm::Script::AssertMalformedCommand.new(loc, mod, "unexpected end")
  # cmd.message # => "unexpected end"
  # ```
  class AssertMalformedCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    # Creates a new `AssertMalformedCommand`.
    #
    # - `location`: Source location of the command.
    # - `module_cmd`: The `ModuleCommand` expected to be malformed.
    # - `message`: Expected decode/parse error message.
    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Command asserting that a valid module fails during instantiation (e.g. start
  # function trap or out-of-bounds segment):
  # `(assert_uninstantiable (module ...) "message")`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # mod = Awsm::Script::ModuleCommand.new(loc, nil, Awsm::Script::ModuleType::Quote, quoted_source: "(module)")
  # cmd = Awsm::Script::AssertUninstantiableCommand.new(loc, mod, "unreachable")
  # cmd.message # => "unreachable"
  # ```
  class AssertUninstantiableCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    # Creates a new `AssertUninstantiableCommand`.
    #
    # - `location`: Source location of the command.
    # - `module_cmd`: The `ModuleCommand` expected to fail instantiation.
    # - `message`: Expected instantiation failure message.
    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Command asserting that a module fails to link its imports:
  # `(assert_unlinkable (module ...) "message")`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # mod = Awsm::Script::ModuleCommand.new(loc, nil, Awsm::Script::ModuleType::Quote, quoted_source: "(module)")
  # cmd = Awsm::Script::AssertUnlinkableCommand.new(loc, mod, "unknown import")
  # cmd.message # => "unknown import"
  # ```
  class AssertUnlinkableCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    # Creates a new `AssertUnlinkableCommand`.
    #
    # - `location`: Source location of the command.
    # - `module_cmd`: The `ModuleCommand` expected to fail linking.
    # - `message`: Expected linking failure message.
    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Command asserting that executing an action exhausts the call stack:
  # `(assert_exhaustion (action) "message")`.
  #
  # ```
  # loc = Awsm::Script::SourceLocation.new(nil, 1, 1)
  # action = Awsm::Script::InvokeAction.new(nil, "recurse", [] of Awsm::Script::ScriptValue)
  # cmd = Awsm::Script::AssertExhaustionCommand.new(loc, action, "call stack exhausted")
  # cmd.message # => "call stack exhausted"
  # ```
  class AssertExhaustionCommand < Command
    getter action : Action
    getter message : String

    # Creates a new `AssertExhaustionCommand`.
    #
    # - `location`: Source location of the command.
    # - `action`: The `Action` expected to cause stack exhaustion.
    # - `message`: Expected exhaustion error message.
    def initialize(location : SourceLocation, @action : Action, @message : String)
      super(location)
    end
  end
end
