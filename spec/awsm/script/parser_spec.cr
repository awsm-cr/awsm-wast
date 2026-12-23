require "../../spec_helper"
require "../../../src/awsm/script"

describe Awsm::Script::Parser do
  describe ".parse" do
    it "parses a simple module" do
      source = "(module)"
      script = Awsm::Script::Parser.parse(source)
      script.commands.size.should eq 1
      script.commands[0].should be_a(Awsm::Script::ModuleCommand)
    end

    it "parses a named module" do
      source = "(module $test)"
      script = Awsm::Script::Parser.parse(source)
      cmd = script.commands[0].as(Awsm::Script::ModuleCommand)
      cmd.name.should eq "$test"
    end

    it "parses a module with a function" do
      source = <<-WAST
        (module
          (func (export "add") (param i32 i32) (result i32)
            local.get 0
            local.get 1
            i32.add))
        WAST
      script = Awsm::Script::Parser.parse(source)
      script.commands.size.should eq 1
      cmd = script.commands[0].as(Awsm::Script::ModuleCommand)
      cmd.ast_module.not_nil!.functions.size.should eq 1
    end

    it "parses assert_return with invoke" do
      source = <<-WAST
        (module
          (func (export "add") (param i32 i32) (result i32)
            local.get 0
            local.get 1
            i32.add))
        (assert_return (invoke "add" (i32.const 1) (i32.const 2)) (i32.const 3))
        WAST
      script = Awsm::Script::Parser.parse(source)
      script.commands.size.should eq 2

      assert_cmd = script.commands[1].as(Awsm::Script::AssertReturnCommand)
      invoke = assert_cmd.action.as(Awsm::Script::InvokeAction)
      invoke.function_name.should eq "add"
      invoke.args.size.should eq 2
      invoke.args[0].to_runtime_value.as_i32.should eq 1
      invoke.args[1].to_runtime_value.as_i32.should eq 2

      assert_cmd.expected.size.should eq 1
      assert_cmd.expected[0].to_runtime_value.as_i32.should eq 3
    end

    it "parses assert_trap" do
      source = <<-WAST
        (module
          (func (export "trap") unreachable))
        (assert_trap (invoke "trap") "unreachable")
        WAST
      script = Awsm::Script::Parser.parse(source)
      script.commands.size.should eq 2

      trap_cmd = script.commands[1].as(Awsm::Script::AssertTrapCommand)
      trap_cmd.message.should eq "unreachable"
    end

    it "parses register command" do
      source = <<-WAST
        (module $M (func (export "f")))
        (register "test" $M)
        WAST
      script = Awsm::Script::Parser.parse(source)
      script.commands.size.should eq 2

      reg_cmd = script.commands[1].as(Awsm::Script::RegisterCommand)
      reg_cmd.namespace.should eq "test"
      reg_cmd.module_name.should eq "$M"
    end

    it "parses assert_invalid" do
      source = <<-WAST
        (assert_invalid
          (module (func (result i32)))
          "type mismatch")
        WAST
      script = Awsm::Script::Parser.parse(source)
      script.commands.size.should eq 1

      invalid_cmd = script.commands[0].as(Awsm::Script::AssertInvalidCommand)
      invalid_cmd.message.should eq "type mismatch"
    end

    it "parses binary module" do
      source = <<-WAST
        (module binary "\\00asm\\01\\00\\00\\00")
        WAST
      script = Awsm::Script::Parser.parse(source)
      cmd = script.commands[0].as(Awsm::Script::ModuleCommand)
      cmd.module_type.should eq Awsm::Script::ModuleType::Binary
      cmd.binary_data.not_nil!.size.should eq 8
    end

    it "parses quoted module" do
      source = <<-WAST
        (module quote "(module)")
        WAST
      script = Awsm::Script::Parser.parse(source)
      cmd = script.commands[0].as(Awsm::Script::ModuleCommand)
      cmd.module_type.should eq Awsm::Script::ModuleType::Quote
      cmd.quoted_source.should eq "(module)"
    end

    it "parses f32 NaN patterns" do
      source = <<-WAST
        (module (func (export "f") (result f32) f32.const nan))
        (assert_return (invoke "f") (f32.const nan:canonical))
        WAST
      script = Awsm::Script::Parser.parse(source)
      assert_cmd = script.commands[1].as(Awsm::Script::AssertReturnCommand)
      assert_cmd.expected[0].nan_pattern.should eq Awsm::Script::NanPattern::Canonical
    end

    it "parses ref.null func" do
      source = "(assert_return (invoke \"f\") (ref.null func))"
      # This needs a module first to be valid, but we can at least parse it standalone
      script = Awsm::Script::Parser.parse(source)
      assert_cmd = script.commands[0].as(Awsm::Script::AssertReturnCommand)
      assert_cmd.expected[0].kind.should eq Awsm::Script::ScriptValue::Kind::FuncRef
      assert_cmd.expected[0].is_null.should be_true
    end

    it "parses ref.null extern" do
      source = "(assert_return (invoke \"f\") (ref.null extern))"
      script = Awsm::Script::Parser.parse(source)
      assert_cmd = script.commands[0].as(Awsm::Script::AssertReturnCommand)
      assert_cmd.expected[0].kind.should eq Awsm::Script::ScriptValue::Kind::ExternRef
      assert_cmd.expected[0].is_null.should be_true
    end

    it "parses multiple commands" do
      source = <<-WAST
        (module
          (func (export "f") (param i32) (result i32)
            local.get 0))
        (assert_return (invoke "f" (i32.const 0)) (i32.const 0))
        (assert_return (invoke "f" (i32.const 1)) (i32.const 1))
        (assert_return (invoke "f" (i32.const -1)) (i32.const -1))
        WAST
      script = Awsm::Script::Parser.parse(source)
      script.commands.size.should eq 4
    end

    it "parses i64 values" do
      source = "(assert_return (invoke \"f\") (i64.const 9223372036854775807))"
      script = Awsm::Script::Parser.parse(source)
      assert_cmd = script.commands[0].as(Awsm::Script::AssertReturnCommand)
      assert_cmd.expected[0].to_runtime_value.as_i64.should eq Int64::MAX
    end

    it "parses hex integers" do
      source = "(assert_return (invoke \"f\") (i32.const 0xFFFFFFFF))"
      script = Awsm::Script::Parser.parse(source)
      assert_cmd = script.commands[0].as(Awsm::Script::AssertReturnCommand)
      assert_cmd.expected[0].to_runtime_value.as_i32.should eq -1
    end

    it "parses negative integers" do
      source = "(assert_return (invoke \"f\") (i32.const -42))"
      script = Awsm::Script::Parser.parse(source)
      assert_cmd = script.commands[0].as(Awsm::Script::AssertReturnCommand)
      assert_cmd.expected[0].to_runtime_value.as_i32.should eq -42
    end

    it "parses float values" do
      source = "(assert_return (invoke \"f\") (f64.const 3.14159))"
      script = Awsm::Script::Parser.parse(source)
      assert_cmd = script.commands[0].as(Awsm::Script::AssertReturnCommand)
      assert_cmd.expected[0].to_runtime_value.as_f64.should be_close(3.14159, 0.00001)
    end

    it "parses assert_exhaustion" do
      source = <<-WAST
        (module (func (export "loop") (call 0)))
        (assert_exhaustion (invoke "loop") "call stack exhausted")
        WAST
      script = Awsm::Script::Parser.parse(source)
      exh_cmd = script.commands[1].as(Awsm::Script::AssertExhaustionCommand)
      exh_cmd.message.should eq "call stack exhausted"
    end
  end

  describe "ScriptValue#matches?" do
    it "matches i32 values" do
      expected = Awsm::Script::ScriptValue.i32(42)
      actual = Awsm::Runtime::Value.i32(42)
      expected.matches?(actual).should be_true

      wrong = Awsm::Runtime::Value.i32(43)
      expected.matches?(wrong).should be_false
    end

    it "matches i64 values" do
      expected = Awsm::Script::ScriptValue.i64(9223372036854775807_i64)
      actual = Awsm::Runtime::Value.i64(9223372036854775807_i64)
      expected.matches?(actual).should be_true
    end

    it "matches f32 values exactly by bits" do
      expected = Awsm::Script::ScriptValue.f32(3.14_f32)
      actual = Awsm::Runtime::Value.f32(3.14_f32)
      expected.matches?(actual).should be_true
    end

    it "matches canonical NaN" do
      expected = Awsm::Script::ScriptValue.f32_nan(Awsm::Script::NanPattern::Canonical)
      actual = Awsm::Runtime::Value.f32(Float32::NAN)
      expected.matches?(actual).should be_true
    end

    it "matches null funcref" do
      expected = Awsm::Script::ScriptValue.func_ref_null
      actual = Awsm::Runtime::Value.func_ref(nil)
      expected.matches?(actual).should be_true
    end

    it "matches null externref" do
      expected = Awsm::Script::ScriptValue.extern_ref_null
      actual = Awsm::Runtime::Value.extern_ref(nil)
      expected.matches?(actual).should be_true
    end
  end
end
