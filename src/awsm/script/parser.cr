module Awsm::Script
  # Parses scripts. Modules in them are parsed by `Text::Parser`.
  class Parser
    # Keywords of module definitions. A script can consist of just those.
    private DEFINITIONS = %w(type rec import func table memory global tag export start elem data)

    # Results that only tell the type of a reference.
    private REFERENCE_PATTERNS = {
      "ref.any" => Types::AbstractHeapType::Any,
      "ref.eq"  => Types::AbstractHeapType::Eq,
      "ref.i31" => Types::AbstractHeapType::I31,
      # From the shared-everything-threads proposal.
      "ref.i31_shared" => Types::AbstractHeapType::I31,
      "ref.struct"     => Types::AbstractHeapType::Struct,
      "ref.array"      => Types::AbstractHeapType::Array,
      "ref.func"       => Types::AbstractHeapType::Func,
      "ref.exn"        => Types::AbstractHeapType::Exn,
      "ref.extern"     => Types::AbstractHeapType::Extern,
    }

    # How deep threads can start each other. Every level takes native stack.
    private MAX_THREAD_DEPTH = 64

    # Vector shapes by name: the number of lanes and their size in bits.
    private SHAPES = {
      "i8x16" => {16, 8}, "i16x8" => {8, 16}, "i32x4" => {4, 32}, "i64x2" => {2, 64},
      "f32x4" => {4, 32}, "f64x2" => {2, 64},
    }

    # Parses *source*. Raises `Text::ParserError` if it is malformed; *filename*
    # is for error messages.
    def self.parse(source : String, filename : String? = nil) : Script
      new(Text::TokenStream.new(source, filename, annotations: Text::Lexer::CORE_ANNOTATIONS), source, filename).parse
    end

    # Parses the file at *path*.
    def self.parse_file(path : String) : Script
      parse(File.read(path), path)
    end

    @thread_depth = 0

    private def initialize(@tokens : Text::TokenStream, @source : String, @filename : String?)
    end

    protected def parse : Script
      commands = [] of Command
      if @tokens.peek(1).kind.atom? && @tokens.peek(1).text.in?(DEFINITIONS)
        location = @tokens.location
        commands << ModuleCommand.new(location, nil, Text::Parser.new(@tokens, @filename).parse_fields)
      else
        while @tokens.peek.kind.left_paren?
          commands << command
        end
      end
      @tokens.unexpected unless @tokens.peek.kind.end_of_file?
      Script.new(commands, @filename)
    end

    private def command : Command
      keyword = @tokens.peek(1)
      location = @tokens.location
      case keyword.text
      when "module"        then module_or_instance
      when "invoke", "get" then ActionCommand.new(location, action)
      else
        @tokens.next
        @tokens.keyword
        command = command(keyword, location)
        @tokens.close
        command
      end
    end

    # Reads a command after its *keyword*.
    private def command(keyword : Text::Token, location : Text::Location) : Command
      case keyword.text
      when "register"      then RegisterCommand.new(location, @tokens.name, name?)
      when "assert_return" then AssertReturnCommand.new(location, action, list { expectation })
      when "assert_trap"
        return assert_module(location, :uninstantiable) if @tokens.opening?("module")
        AssertFailureCommand.new(location, action, :trap, @tokens.string)
      when "assert_exhaustion"       then AssertFailureCommand.new(location, action, :exhaustion, @tokens.string)
      when "assert_exception"        then AssertFailureCommand.new(location, action, :exception, "")
      when "assert_malformed"        then assert_module(location, :malformed)
      when "assert_invalid"          then assert_module(location, :invalid)
      when "assert_malformed_custom" then assert_module(location, :malformed_custom)
      when "assert_invalid_custom"   then assert_module(location, :invalid_custom)
      when "assert_unlinkable"       then assert_module(location, :unlinkable)
      when "thread"                  then thread(location)
      when "wait"                    then WaitCommand.new(location, name? || @tokens.unexpected)
      else                                @tokens.unexpected(keyword)
      end
    end

    private def thread(location : Text::Location) : ThreadCommand
      @tokens.fail("threads are nested too deeply", @tokens.peek) if @thread_depth >= MAX_THREAD_DEPTH
      name = name? || @tokens.unexpected
      if @tokens.open?("shared")
        @tokens.open("module")
        shared = name? || @tokens.unexpected
        2.times { @tokens.close }
      end
      @thread_depth += 1
      commands = list { command.as(Command) }
      @thread_depth -= 1
      ThreadCommand.new(location, name, shared, commands)
    end

    private def assert_module(location : Text::Location, kind : AssertModuleCommand::Kind) : AssertModuleCommand
      # Annotations are checked by the parser, which cannot read such a module.
      target = kind.invalid_custom? && !quoted? ? unread_module : module_or_instance
      AssertModuleCommand.new(location, kind, target, @tokens.string)
    end

    # Whether a module in the binary format or in quotes follows.
    private def quoted? : Bool
      {1, 2, 3}.any? { |ahead| @tokens.peek(ahead).atom?("binary") || @tokens.peek(ahead).atom?("quote") }
    end

    # Skips a module in the text format, and returns it as if it were in quotes.
    private def unread_module : ModuleCommand
      start = @tokens.peek
      location = @tokens.location
      @tokens.unexpected unless @tokens.opening?("module")
      depth = 0
      loop do
        case (token = @tokens.next).kind
        when .left_paren?, .annotation? then depth += 1
        when .right_paren?              then depth -= 1
        when .end_of_file?              then @tokens.unexpected(token)
        end
        next unless depth == 0
        text = @source.byte_slice(start.offset, token.offset + 1 - start.offset)
        return ModuleCommand.new(location, nil, QuotedModule.new(text))
      end
    end

    # Reads the name of a module or instance, if there is one.
    private def name? : String?
      @tokens.id?.try(&.text)
    end

    # Reads until the closing parenthesis, which is not consumed.
    private def list(& : -> T) : Array(T) forall T
      result = [] of T
      until @tokens.closing?
        result << yield
      end
      result
    end

    private def module_or_instance : DefinitionCommand
      location = @tokens.location
      @tokens.open("module")
      if @tokens.keyword?("instance")
        name = name?
        # A single name is that of the definition.
        definition = name?
        name, definition = nil, name unless definition
        command = InstanceCommand.new(location, name, definition)
      else
        definition_only = @tokens.keyword?("definition")
        name = name?
        source = if @tokens.keyword?("binary")
                   BinaryModule.new(@tokens.strings)
                 elsif @tokens.keyword?("quote")
                   QuotedModule.new(String.new(@tokens.strings))
                 else
                   Text::Parser.new(@tokens, @filename).parse_fields
                 end
        command = ModuleCommand.new(location, name, source, definition_only)
      end
      @tokens.close
      command
    end

    private def action : Action
      if @tokens.open?("invoke")
        action = Invoke.new(name?, @tokens.name, list { argument })
      else
        @tokens.open("get")
        action = Get.new(name?, @tokens.name)
      end
      @tokens.close
      action
    end

    private def argument : Argument
      token = @tokens.peek
      value = expectation
      value.is_a?(Argument) && value != NullReference.new(nil) ? value : @tokens.unexpected(token)
    end

    # Reads a result, of which arguments are a special case.
    private def expectation(alternative = false) : Expectation
      @tokens.unexpected unless @tokens.next.kind.left_paren?
      keyword = @tokens.keyword_token
      result = case keyword.text
               when "i32.const"  then Numeric.new(Runtime::Value.i32(@tokens.integer(32).to_u32.unsafe_as(Int32)))
               when "i64.const"  then Numeric.new(Runtime::Value.i64(@tokens.integer(64).unsafe_as(Int64)))
               when "f32.const"  then float(Types::ValueType::F32)
               when "f64.const"  then float(Types::ValueType::F64)
               when "v128.const" then vector
               when "ref.null"   then NullReference.new(@tokens.closing? ? nil : heap_type)
               when "ref.host"   then HostReference.new(@tokens.u32, external: false)
               when "either"
                 @tokens.unexpected(keyword) if alternative
                 Either.new(list { expectation(alternative: true) })
               else
                 type = REFERENCE_PATTERNS[keyword.text]? || @tokens.unexpected(keyword)
                 type.extern? && @tokens.number? ? HostReference.new(@tokens.u32, external: true) : ReferencePattern.new(type)
               end
      @tokens.close
      result
    end

    # Reads an abstract heap type, the only kind that means anything outside
    # of a module.
    private def heap_type : Types::HeapType
      token = @tokens.peek
      Types::HeapType.abstract(Types::AbstractHeapType.from_wat(@tokens.keyword) || @tokens.unexpected(token))
    end

    private def nan_kind? : NanKind?
      return NanKind::Canonical if @tokens.keyword?("nan:canonical")
      NanKind::Arithmetic if @tokens.keyword?("nan:arithmetic")
    end

    private def float(type : Types::ValueType) : Numeric | FloatPattern
      if kind = nan_kind?
        FloatPattern.new(type, type.f32? ? 32 : 64, [kind] of UInt64 | NanKind)
      else
        Numeric.new(type.f32? ? Runtime::Value.f32(@tokens.f32) : Runtime::Value.f64(@tokens.f64))
      end
    end

    private def vector : Numeric | FloatPattern
      shape = @tokens.keyword_token
      count, size = SHAPES[shape.text]? || @tokens.unexpected(shape)
      float = shape.text.starts_with?('f')
      lanes = Array(UInt64 | NanKind).new(count) do
        next @tokens.integer(size) unless float
        nan_kind? || (size == 32 ? @tokens.f32.unsafe_as(UInt32).to_u64 : @tokens.f64.unsafe_as(UInt64))
      end
      return FloatPattern.new(Types::ValueType::V128, size, lanes) if lanes.any?(NanKind)

      halves = StaticArray(UInt64, 2).new(0)
      lanes.each_with_index do |lane, index|
        half, position = (index * size).divmod(64)
        halves[half] |= lane.as(UInt64) << position
      end
      Numeric.new(Runtime::Value.v128(Runtime::V128.new(halves[0], halves[1])))
    end
  end
end
