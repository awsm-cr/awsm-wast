require "awsm-ast"

module Awsm::Script
  # Source location for error messages
  record SourceLocation, file : String?, line : Int32, column : Int32 do
    def to_s(io : IO) : Nil
      if f = file
        io << f << ":"
      end
      io << line << ":" << column
    end
  end

  # NaN pattern for float comparisons in assertions
  enum NanPattern
    Canonical  # nan:canonical - must be a canonical NaN
    Arithmetic # nan:arithmetic - any arithmetic NaN
  end

  # Value literal in WAST scripts (for args and expected results)
  struct ScriptValue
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

    def initialize(@kind : Kind, @i32_value = nil, @i64_value = nil,
                   @f32_bits = nil, @f64_bits = nil,
                   @v128_value = nil, @v128_shape = nil, @v128_nan_lanes = nil,
                   @alternatives = nil,
                   @is_null = false, @func_index = nil, @nan_pattern = nil)
    end

    # Factory methods
    def self.i32(value : Int32) : ScriptValue
      new(Kind::I32, i32_value: value)
    end

    def self.i64(value : Int64) : ScriptValue
      new(Kind::I64, i64_value: value)
    end

    def self.f32(value : Float32) : ScriptValue
      new(Kind::F32, f32_bits: value.unsafe_as(UInt32))
    end

    def self.f32_bits(bits : UInt32) : ScriptValue
      new(Kind::F32, f32_bits: bits)
    end

    def self.f32_nan(pattern : NanPattern) : ScriptValue
      new(Kind::F32, f32_bits: Float32::NAN.unsafe_as(UInt32), nan_pattern: pattern)
    end

    def self.f64(value : Float64) : ScriptValue
      new(Kind::F64, f64_bits: value.unsafe_as(UInt64))
    end

    def self.f64_bits(bits : UInt64) : ScriptValue
      new(Kind::F64, f64_bits: bits)
    end

    def self.f64_nan(pattern : NanPattern) : ScriptValue
      new(Kind::F64, f64_bits: Float64::NAN.unsafe_as(UInt64), nan_pattern: pattern)
    end

    def self.v128(value : Runtime::V128, shape : String? = nil, nan_lanes : Array(NanPattern?)? = nil) : ScriptValue
      new(Kind::V128, v128_value: value, v128_shape: shape, v128_nan_lanes: nan_lanes)
    end

    def self.either(alternatives : Array(ScriptValue)) : ScriptValue
      new(Kind::Either, alternatives: alternatives)
    end

    def self.func_ref_null : ScriptValue
      new(Kind::FuncRef, is_null: true)
    end

    def self.func_ref(index : UInt32) : ScriptValue
      new(Kind::FuncRef, is_null: false, func_index: index)
    end

    def self.extern_ref_null : ScriptValue
      new(Kind::ExternRef, is_null: true)
    end

    def self.extern_ref(index : UInt32) : ScriptValue
      new(Kind::ExternRef, is_null: false, func_index: index)
    end

    # Convert to runtime value for execution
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

    # Check if a runtime value matches this expected value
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

  # Action types (invoke or get)
  abstract class Action
    getter module_name : String? # Optional $module reference

    def initialize(@module_name)
    end
  end

  class InvokeAction < Action
    getter function_name : String
    getter args : Array(ScriptValue)

    def initialize(module_name : String?, @function_name : String, @args : Array(ScriptValue))
      super(module_name)
    end
  end

  class GetAction < Action
    getter global_name : String

    def initialize(module_name : String?, @global_name : String)
      super(module_name)
    end
  end

  # Module type variants
  enum ModuleType
    Wat    # Regular (module ...)
    Binary # (module binary "...")
    Quote  # (module quote "...")
  end

  # Script containing commands
  class Script
    getter source_filename : String?
    getter commands : Array(Command)

    def initialize(@source_filename : String?, @commands : Array(Command) = [] of Command)
    end
  end

  # Base class for all script commands
  abstract class Command
    getter location : SourceLocation

    def initialize(@location : SourceLocation)
    end
  end

  # Module definition - can be WAT, binary, or quoted
  class ModuleCommand < Command
    getter name : String? # Optional $name
    getter module_type : ModuleType
    getter ast_module : AST::Module? # Parsed module (for WAT type)
    getter binary_data : Bytes?      # Raw bytes (for Binary type)
    getter quoted_source : String?   # WAT source string (for Quote type)

    def initialize(location : SourceLocation, @name : String?, @module_type : ModuleType,
                   @ast_module : AST::Module? = nil, @binary_data : Bytes? = nil, @quoted_source : String? = nil)
      super(location)
    end
  end

  # Register a module's exports under a namespace
  class RegisterCommand < Command
    getter namespace : String    # The name to register as
    getter module_name : String? # Optional $module reference

    def initialize(location : SourceLocation, @namespace : String, @module_name : String? = nil)
      super(location)
    end
  end

  # Action command (just invoke/get, no assertion)
  class ActionCommand < Command
    getter action : Action

    def initialize(location : SourceLocation, @action : Action)
      super(location)
    end
  end

  # Assert return command
  class AssertReturnCommand < Command
    getter action : Action
    getter expected : Array(ScriptValue)

    def initialize(location : SourceLocation, @action : Action, @expected : Array(ScriptValue))
      super(location)
    end
  end

  # Assert trap command
  class AssertTrapCommand < Command
    getter action : Action
    getter message : String

    def initialize(location : SourceLocation, @action : Action, @message : String)
      super(location)
    end

    # Also support trap assertion for module instantiation
    getter? module_command : ModuleCommand?

    def initialize(location : SourceLocation, @module_command : ModuleCommand, @message : String)
      super(location)
      @action = InvokeAction.new(nil, "", [] of ScriptValue) # Dummy action
    end
  end

  # Assert invalid module command
  class AssertInvalidCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Assert malformed module command
  class AssertMalformedCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Assert uninstantiable module command
  class AssertUninstantiableCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Assert unlinkable module command
  class AssertUnlinkableCommand < Command
    getter module_cmd : ModuleCommand
    getter message : String

    def initialize(location : SourceLocation, @module_cmd : ModuleCommand, @message : String)
      super(location)
    end
  end

  # Assert exhaustion command (stack overflow)
  class AssertExhaustionCommand < Command
    getter action : Action
    getter message : String

    def initialize(location : SourceLocation, @action : Action, @message : String)
      super(location)
    end
  end
end
