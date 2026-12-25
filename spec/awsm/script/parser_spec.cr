require "../../spec_helper"

include Awsm::Script

private alias Value = Awsm::Runtime::Value
private alias Heap = Awsm::Types::AbstractHeapType

private def command(source : String) : Command
  commands = Parser.parse(source).commands
  commands.size.should eq(1)
  commands.first
end

private def result(source : String) : Expectation
  command(%[(assert_return (invoke "f") #{source})]).as(AssertReturnCommand).expected.first
end

describe Parser do
  describe "modules" do
    it "reads named modules" do
      mod = command(%[(module $m (func (export "f") (result i32) (i32.const 1)))]).as(ModuleCommand)
      mod.type.should eq("module")
      mod.name.should eq("m")
      mod.definition?.should be_false
      mod.ast_module.should be(mod.decode)
      mod.decode.functions.size.should eq(1)
    end

    it "reads a script that is a single module without parentheses" do
      command("(func) (memory 1)").as(ModuleCommand).decode.functions.size.should eq(1)
    end

    it "decodes binary modules on demand" do
      mod = command(%[(module binary "\\00asm" "\\01\\00\\00\\00")]).as(ModuleCommand)
      mod.source.as(BinaryModule).bytes.size.should eq(8)
      mod.ast_module.should be_nil
      mod.decode.functions.should be_empty
      expect_raises(Awsm::Error::Base) { command(%[(module binary "bad")]).as(ModuleCommand).decode }
    end

    it "decodes quoted modules on demand" do
      mod = command(%[(module quote "(func" ")")]).as(ModuleCommand)
      mod.source.should be_a(QuotedModule)
      mod.decode.functions.size.should eq(1)
      expect_raises(Awsm::Text::ParserError) { command(%[(module quote "(func")]).as(ModuleCommand).decode }
    end

    it "reads definitions and instances" do
      definition, instance = Parser.parse("(module definition $d (func)) (module instance $i $d)").commands
      definition.type.should eq("module_definition")
      definition.as(ModuleCommand).definition?.should be_true
      instance.type.should eq("module_instance")
      instance.as(InstanceCommand).name.should eq("i")
      instance.as(InstanceCommand).definition.should eq("d")
    end
  end

  it "reads registrations" do
    register = command(%[(register "env" $m)]).as(RegisterCommand)
    register.type.should eq("register")
    register.namespace.should eq("env")
    register.instance.should eq("m")
  end

  describe "actions" do
    it "reads invocations with arguments" do
      action = command(%[(invoke $m "f" (i32.const -1) (ref.null extern) (ref.extern 7) (ref.host 8))]).as(ActionCommand)
      action.type.should eq("action")
      invoke = action.action.as(Invoke)
      invoke.instance.should eq("m")
      invoke.name.should eq("f")
      invoke.arguments[0].as(Numeric).value.as_i32.should eq(-1)
      invoke.arguments[1].should eq(NullReference.new(Awsm::Types::HeapType.abstract(Heap::Extern)))
      invoke.arguments[2].should eq(HostReference.new(7_u32, true))
      invoke.arguments[3].should eq(HostReference.new(8_u32, false))
    end

    it "reads global accesses" do
      command(%[(get "g")]).as(ActionCommand).action.should eq(Get.new(nil, "g"))
    end
  end

  describe "assertions" do
    it "reads expected failures of actions" do
      trap, exhaustion, exception = Parser.parse(<<-WAST).commands.map(&.as(AssertFailureCommand))
        (assert_trap (invoke "f") "unreachable")
        (assert_exhaustion (invoke "f") "call stack exhausted")
        (assert_exception (invoke "f"))
        WAST
      {trap.type, trap.kind.trap?, trap.message}.should eq({"assert_trap", true, "unreachable"})
      {exhaustion.type, exhaustion.kind.exhaustion?}.should eq({"assert_exhaustion", true})
      {exception.type, exception.kind.exception?, exception.message}.should eq({"assert_exception", true, ""})
      exhaustion.location.line.should eq(2)
    end

    it "reads expected failures of modules" do
      kinds = {
        %[(assert_malformed (module quote "(") "a")]    => AssertModuleCommand::Kind::Malformed,
        %[(assert_invalid (module (func br 1)) "a")]    => AssertModuleCommand::Kind::Invalid,
        %[(assert_malformed_custom (module quote) "a")] => AssertModuleCommand::Kind::MalformedCustom,
        %[(assert_invalid_custom (module quote) "a")]   => AssertModuleCommand::Kind::InvalidCustom,
        %[(assert_unlinkable (module) "a")]             => AssertModuleCommand::Kind::Unlinkable,
        %[(assert_trap (module (func) (start 0)) "a")]  => AssertModuleCommand::Kind::Uninstantiable,
      }
      kinds.each do |source, kind|
        assertion = command(source).as(AssertModuleCommand)
        assertion.kind.should eq(kind)
        assertion.message.should eq("a")
        assertion.target.should be_a(ModuleCommand)
        assertion.type.should eq("assert_#{kind.to_s.underscore}")
      end
    end
  end

  describe "expected results" do
    it "compares numbers by type and bits" do
      result("(i32.const 0xffffffff)").as(Numeric).matches?(Value.i32(-1)).should be_true
      result("(i32.const 1)").as(Numeric).matches?(Value.i64(1)).should be_false
      result("(i64.const 9223372036854775807)").as(Numeric).matches?(Value.i64(Int64::MAX)).should be_true
      result("(f32.const -0.0)").as(Numeric).matches?(Value.f32(0_f32)).should be_false
      result("(f64.const nan:0x1)").as(Numeric).matches?(Value.f64(0x7ff0000000000001_u64.unsafe_as(Float64))).should be_true
      result("(v128.const i64x2 1 2)").as(Numeric).matches?(Value.i32(1)).should be_false
    end

    it "matches kinds of NaN" do
      canonical = result("(f32.const nan:canonical)").as(FloatPattern)
      arithmetic = result("(f32.const nan:arithmetic)").as(FloatPattern)
      {0x7fc00000_u32 => {true, true}, 0xffc00000_u32 => {true, true}, 0x7fc00001_u32 => {false, true},
       0x7f800001_u32 => {false, false}, 0x3f800000_u32 => {false, false}}.each do |bits, expected|
        value = Value.f32(bits.unsafe_as(Float32))
        {canonical.matches?(value), arithmetic.matches?(value)}.should eq(expected)
      end
      canonical.matches?(Value.f64(Float64::NAN)).should be_false
      result("(f64.const nan:canonical)").as(FloatPattern).matches?(Value.f64(-Float64::NAN)).should be_true
    end

    it "matches the lanes of vectors" do
      pattern = result("(v128.const f32x4 1 nan:canonical nan:arithmetic 0)").as(FloatPattern)
      lanes = {0x3f800000_u32, 0x7fc00000_u32, 0x7fc00001_u32, 0_u32}
      pattern.matches?(vector(lanes)).should be_true
      pattern.matches?(vector(lanes.reverse)).should be_false
      result("(v128.const f64x2 nan:canonical 0)").as(FloatPattern)
        .matches?(vector({0_u32, 0x7ff80000_u32, 0_u32, 0_u32})).should be_true
    end

    it "reads references" do
      result("(ref.null)").should eq(NullReference.new(nil))
      result("(ref.func)").should eq(ReferencePattern.new(Heap::Func))
      result("(ref.i31)").should eq(ReferencePattern.new(Heap::I31))
      result("(ref.extern 1)").should eq(HostReference.new(1_u32, true))
    end

    it "reads alternatives" do
      result("(either (i32.const 1) (i32.const 2))").as(Either).alternatives.size.should eq(2)
    end
  end

  describe "threads" do
    it "reads what a thread does and which module it shares" do
      thread, wait = Parser.parse(<<-WAST).commands
        (thread $T (shared (module $Mem))
          (register "mem" $Mem)
          (thread $U (invoke "f")))
        (wait $T)
        WAST
      thread = thread.as(ThreadCommand)
      {thread.type, thread.name, thread.shared}.should eq({"thread", "T", "Mem"})
      thread.commands.map(&.type).should eq ["register", "thread"]
      thread.commands[1].as(ThreadCommand).shared.should be_nil
      wait = wait.as(WaitCommand)
      {wait.type, wait.thread}.should eq({"wait", "T"})
    end

    it "bounds how deep they are nested" do
      nested = ->(depth : Int32) { "(thread $t " * depth + ")" * depth }
      command(nested.call(64)).should be_a(ThreadCommand)
      expect_raises(Awsm::Text::ParserError, "nested too deeply") { Parser.parse(nested.call(65)) }
      expect_raises(Awsm::Text::ParserError, "nested too deeply") { Parser.parse(nested.call(1_000_000)) }
    end
  end

  it "remembers the file name" do
    script = Parser.parse("(module)", "a.wast")
    script.filename.should eq("a.wast")
    expect_raises(Awsm::Text::ParserError, "a.wast:1:") { Parser.parse("(bogus)", "a.wast") }
  end

  it "rejects malformed scripts with a typed error" do
    [%[(module], %[(module) x], %[(assert_return)], %[(assert_return (invoke f))], %[(assert_trap (invoke "f"))],
     %[(invoke "f" (i32.const nan))], %[(register)], %[(invoke "f" (i32.add))], %[(assert_invalid (func) "x")],
     "(thread)", "(wait)", "(thread $t (shared))", "(thread $t (shared (module)))", "(thread $t"].each do |source|
      expect_raises(Awsm::Text::ParserError) { Parser.parse(source) }
    end
  end
end

private def vector(lanes : Tuple(UInt32, UInt32, UInt32, UInt32)) : Value
  Value.v128(Awsm::Runtime::V128.new(lanes[0].to_u64 | lanes[1].to_u64 << 32, lanes[2].to_u64 | lanes[3].to_u64 << 32))
end
