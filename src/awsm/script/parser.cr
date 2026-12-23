require "big"
require "awsm-wat"

require "awsm-wasm"
require "./ast"

# WAST (WebAssembly Script Test) parser namespace.
#
# ```
# script = Awsm::Script::Parser.parse("(module)")
# script.commands.size # => 1
# ```
module Awsm::Script
  # Parser for WAST (WebAssembly Script Test) format.
  #
  # WAST extends WAT with script-level commands for testing:
  # - Module definitions (regular, binary, or quoted)
  # - Assertions (`assert_return`, `assert_trap`, `assert_invalid`, etc.)
  # - Module registration
  # - Direct invocations and global reads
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
  # script.commands.size # => 2
  # ```
  class Parser
    @lexer : Text::Lexer
    @current_token : Text::Token
    @filename : String?
    @current_module : AST::Module?
    @current_table_names : Hash(String, UInt32)?

    # Creates a new `Parser` reading tokens from `lexer`.
    #
    # - `lexer`: A `Text::Lexer` initialized with the WAST source text.
    # - `filename`: Optional source filename attached to parsed `SourceLocation`s and the resulting `Script`.
    def initialize(@lexer : Text::Lexer, @filename : String? = nil)
      @current_token = @lexer.next_token
      @current_module = nil
      @current_table_names = nil
    end

    # Parses a WAST script from a `String`.
    #
    # - `source`: The WAST source text to parse.
    # - `filename`: Optional source filename used in `SourceLocation` diagnostics.
    # - Returns: The parsed `Script` containing all top-level commands.
    #
    # ```
    # script = Awsm::Script::Parser.parse("(module) (register \"m\")")
    # script.commands.size # => 2
    # ```
    def self.parse(source : String, filename : String? = nil) : Script
      lexer = Text::Lexer.new(source)
      parser = new(lexer, filename)
      parser.parse
    end

    # Reads and parses a WAST script from the file at `path`.
    #
    # - `path`: Filesystem path to a `.wast` file.
    # - Returns: The parsed `Script` with `source_filename` set to `path`.
    #
    # ```
    # script = Awsm::Script::Parser.parse_file("spec/fixtures/add.wast")
    # script.source_filename # => "spec/fixtures/add.wast"
    # ```
    def self.parse_file(path : String) : Script
      source = File.read(path)
      parse(source, path)
    end

    # Parses all remaining commands from the lexer into a `Script`.
    #
    # - Returns: A `Script` containing every parsed `Command` until EOF.
    #
    # ```
    # lexer = Awsm::Text::Lexer.new("(module)")
    # script = Awsm::Script::Parser.new(lexer).parse
    # script.commands.size # => 1
    # ```
    def parse : Script
      commands = [] of Command
      until current_is_eof?
        commands << parse_command
      end
      Script.new(@filename, commands)
    end

    # Parses and yields each top-level `Command` one at a time until EOF,
    # allowing streaming execution of large WAST scripts.
    #
    # - `block`: Receives each parsed `Command` as it is read.
    # - Returns: `nil`.
    #
    # ```
    # lexer = Awsm::Text::Lexer.new("(module) (register \"m\")")
    # parser = Awsm::Script::Parser.new(lexer)
    # parser.each_command do |cmd|
    #   puts cmd.location
    # end
    # ```
    def each_command(&block : Command -> Nil)
      until current_is_eof?
        yield parse_command
      end
    end

    # Parse a single command
    private def parse_command : Command
      loc = current_location
      expect_lparen

      keyword = peek_keyword
      raise ParseError.new("Expected command keyword", loc) unless keyword

      case keyword
      when "module"
        parse_module_command(loc)
      when "register"
        parse_register_command(loc)
      when "invoke"
        parse_action_command(loc)
      when "get"
        parse_action_command(loc)
      when "assert_return"
        parse_assert_return(loc)
      when "assert_trap"
        parse_assert_trap(loc)
      when "assert_invalid"
        parse_assert_invalid(loc)
      when "assert_malformed"
        parse_assert_malformed(loc)
      when "assert_uninstantiable"
        parse_assert_uninstantiable(loc)
      when "assert_unlinkable"
        parse_assert_unlinkable(loc)
      when "assert_exhaustion"
        parse_assert_exhaustion(loc)
      else
        # Check if this is an inline module item (bare WAT without module wrapper)
        if is_module_item_keyword?(keyword)
          parse_inline_module(loc)
        else
          raise ParseError.new("Unknown command: #{keyword}", loc)
        end
      end
    end

    # Check if a keyword is a module item (func, memory, table, global, etc.)
    private def is_module_item_keyword?(keyword : String) : Bool
      case keyword
      when "func", "memory", "table", "global", "type", "import", "export", "start", "elem", "data"
        true
      else
        false
      end
    end

    # Parse an inline module (bare WAT items without module wrapper)
    # This handles WAST files that have module items directly without (module ...)
    private def parse_inline_module(loc : SourceLocation) : ModuleCommand
      # We need to capture all remaining content and wrap it in a module
      # The lexer has already read the current token, so @current_token contains
      # the keyword (e.g., "func") and we need to get the source from that token's
      # start position onwards.

      # Get the starting offset of the current token (e.g., "func")
      # We need the `(` before it too, so go back 1 character
      token_offset = @current_token.location.offset
      # The source contains everything - get from the opening paren before the keyword
      # We just consumed the `(` via expect_lparen, so get from token_offset - 1
      start_offset = token_offset > 0 ? token_offset - 1 : 0
      remaining_source = @lexer.source[start_offset..]

      # Wrap in a module and use Text::Parser
      wrapped_source = "(module #{remaining_source})"
      ast_module = Text::Parser.parse(wrapped_source)

      # Consume remaining tokens until EOF
      until current_is_eof?
        advance
      end

      ModuleCommand.new(loc, nil, ModuleType::Wat, ast_module: ast_module)
    end

    # Parse (module ...) command
    private def parse_module_command(loc : SourceLocation) : ModuleCommand
      expect_keyword("module")

      # Optional module name
      name : String? = nil
      if current_is_identifier?
        name = consume_identifier
      end

      # Check for module type (binary or quote)
      if current_is_keyword?
        kw = @current_token.value
        case kw
        when "binary"
          return parse_binary_module(loc, name)
        when "quote"
          return parse_quoted_module(loc, name)
        end
      end

      # Regular WAT module - need to parse the body
      # We'll reconstruct the module source and delegate to Text::Parser
      ast_module = parse_wat_module_body(name)

      expect_rparen
      ModuleCommand.new(loc, name, ModuleType::Wat, ast_module: ast_module)
    end

    # Parse (module binary "...") command
    private def parse_binary_module(loc : SourceLocation, name : String?) : ModuleCommand
      expect_keyword("binary")

      # Collect all string segments and convert to binary
      binary_parts = [] of Bytes
      while current_is_string?
        str = expect_string
        binary_parts << decode_binary_string(str)
      end

      # Concatenate all parts
      total_size = binary_parts.sum(&.size)
      binary_data = Bytes.new(total_size)
      offset = 0
      binary_parts.each do |part|
        part.copy_to(binary_data + offset)
        offset += part.size
      end

      expect_rparen
      ModuleCommand.new(loc, name, ModuleType::Binary, binary_data: binary_data)
    end

    # Parse (module quote "...") command
    private def parse_quoted_module(loc : SourceLocation, name : String?) : ModuleCommand
      expect_keyword("quote")

      # Collect all quoted string parts
      quoted_parts = [] of String
      while current_is_string?
        quoted_parts << expect_string
      end

      quoted_source = quoted_parts.join

      expect_rparen
      ModuleCommand.new(loc, name, ModuleType::Quote, quoted_source: quoted_source)
    end

    # Parse WAT module body (after "module" keyword)
    # Uses two-pass parsing to handle forward function references.
    private def parse_wat_module_body(name : String?) : AST::Module
      module_ast = AST::Module.new(@filename)
      @current_module = module_ast

      # Name resolution tables (also set instance variables for instruction parsing)
      type_names = {} of String => UInt32
      func_names = {} of String => UInt32
      table_names = {} of String => UInt32
      memory_names = {} of String => UInt32
      global_names = {} of String => UInt32
      @current_table_names = table_names

      # Store pending function bodies for second-pass parsing
      # Each entry is: {func_index, local_names, body_source}
      pending_func_bodies = [] of Tuple(Int32, Hash(String, UInt32), String)

      # Store pending elem function refs for second-pass resolution
      # Each entry is: {elem_index, func_refs} where func_refs are UInt32 or String
      pending_elem_refs = [] of Tuple(Int32, Array(UInt32 | String))

      # Store pending exports for second-pass resolution (forward function references)
      # Each entry is: {export_name, kind, index_or_name} where index_or_name is UInt32 or String
      pending_exports = [] of Tuple(String, Types::ExternalKind, UInt32 | String)

      # Parse module items until closing paren
      until current_is_rparen?
        break if current_is_eof?

        expect_lparen
        keyword = expect_keyword

        case keyword
        when "type"
          parse_type_def(module_ast, type_names)
        when "import"
          parse_import(module_ast, type_names, func_names, table_names, memory_names, global_names)
        when "func"
          # Parse function header and capture body source for second pass
          parse_func_header_and_capture_body(module_ast, type_names, func_names, global_names, pending_func_bodies)
        when "table"
          parse_table(module_ast, table_names, pending_elem_refs)
        when "memory"
          parse_memory(module_ast, memory_names)
        when "global"
          parse_global(module_ast, global_names)
        when "export"
          parse_export(module_ast, func_names, table_names, memory_names, global_names, pending_exports)
        when "start"
          parse_start(module_ast, func_names)
        when "elem"
          parse_elem(module_ast, table_names, pending_elem_refs)
        when "data"
          parse_data(module_ast, memory_names)
        else
          raise ParseError.new("Unknown module item: #{keyword}", current_location)
        end

        expect_rparen
      end

      # Second pass: parse captured function bodies with complete name tables
      pending_func_bodies.each do |func_idx, local_names, body_source|
        parse_captured_func_body(module_ast, func_idx, local_names, body_source, func_names, global_names, type_names)
      end

      # Second pass: resolve function refs in elem segments
      pending_elem_refs.each do |elem_idx, func_refs|
        elem = module_ast.elements[elem_idx]
        resolved_init = func_refs.map do |ref|
          idx = case ref
                in UInt32
                  ref
                in String
                  func_names[ref]? || raise ParseError.new("Unknown function: #{ref}", current_location)
                end
          [AST::RefFuncInstruction.new(idx)] of AST::Instruction
        end
        # Create new elem with resolved init
        module_ast.elements[elem_idx] = AST::Element.new(
          elem.mode,
          elem.table_idx,
          elem.offset,
          elem.elem_type,
          resolved_init
        )
      end

      # Second pass: resolve forward references in exports
      pending_exports.each do |export_name, kind, index_or_name|
        idx = case index_or_name
              in UInt32
                index_or_name
              in String
                case kind
                when .function?
                  func_names[index_or_name]? || raise ParseError.new("Unknown function: #{index_or_name}", current_location)
                when .table?
                  table_names[index_or_name]? || raise ParseError.new("Unknown table: #{index_or_name}", current_location)
                when .memory?
                  memory_names[index_or_name]? || raise ParseError.new("Unknown memory: #{index_or_name}", current_location)
                when .global?
                  global_names[index_or_name]? || raise ParseError.new("Unknown global: #{index_or_name}", current_location)
                else
                  raise ParseError.new("Unknown export kind", current_location)
                end
              end
        module_ast.exports << AST::Export.new(export_name, kind, idx)
      end

      @current_module = nil
      @current_table_names = nil
      module_ast
    end

    # Parse (register "name" $module?) command
    private def parse_register_command(loc : SourceLocation) : RegisterCommand
      expect_keyword("register")
      namespace = expect_string

      module_name : String? = nil
      if current_is_identifier?
        module_name = consume_identifier
      end

      expect_rparen
      RegisterCommand.new(loc, namespace, module_name)
    end

    # Parse (invoke ...) or (get ...) as standalone action command
    private def parse_action_command(loc : SourceLocation) : ActionCommand
      action = parse_action_inner
      expect_rparen
      ActionCommand.new(loc, action)
    end

    # Parse action (invoke or get) without outer parens
    private def parse_action_inner : Action
      keyword = expect_keyword

      case keyword
      when "invoke"
        parse_invoke_action
      when "get"
        parse_get_action
      else
        raise ParseError.new("Expected 'invoke' or 'get', got '#{keyword}'", current_location)
      end
    end

    # Parse (invoke "func" args...) inside command - parens already consumed for keyword
    private def parse_invoke_action : InvokeAction
      # Optional module name
      module_name : String? = nil
      if current_is_identifier?
        module_name = consume_identifier
      end

      function_name = expect_string

      args = [] of ScriptValue
      while current_is_lparen?
        args << parse_value_literal
      end

      InvokeAction.new(module_name, function_name, args)
    end

    # Parse (get "global") inside command
    private def parse_get_action : GetAction
      module_name : String? = nil
      if current_is_identifier?
        module_name = consume_identifier
      end

      global_name = expect_string

      GetAction.new(module_name, global_name)
    end

    # Parse value literal: (i32.const N), (f32.const N), (ref.null func), etc.
    private def parse_value_literal : ScriptValue
      expect_lparen
      keyword = expect_keyword

      result = case keyword
               when "i32.const"
                 value = parse_i32
                 ScriptValue.i32(value)
               when "i64.const"
                 value = parse_i64
                 ScriptValue.i64(value)
               when "f32.const"
                 parse_f32_value
               when "f64.const"
                 parse_f64_value
               when "v128.const"
                 parse_v128_value
               when "either"
                 alts = [] of ScriptValue
                 while current_is_lparen?
                   alts << parse_value_literal
                 end
                 ScriptValue.either(alts)
               when "ref.null"
                 ref_type = expect_keyword
                 case ref_type
                 when "func"   then ScriptValue.func_ref_null
                 when "extern" then ScriptValue.extern_ref_null
                 else               raise ParseError.new("Unknown ref type: #{ref_type}", current_location)
                 end
               when "ref.func"
                 # ref.func can have either index or name
                 if current_is_identifier?
                   # Named function reference - for now just store 0 as placeholder
                   # Real resolution happens at runtime
                   _name = consume_identifier
                   ScriptValue.func_ref(0_u32)
                 else
                   index = parse_u32
                   ScriptValue.func_ref(index)
                 end
               when "ref.extern"
                 # ref.extern N - used in test scripts for externref values
                 if current_is_rparen?
                   ScriptValue.extern_ref_null
                 else
                   index = parse_u32
                   ScriptValue.extern_ref(index)
                 end
               else
                 raise ParseError.new("Unknown value literal: #{keyword}", current_location)
               end

      expect_rparen
      result
    end

    # Parse f32 value with NaN pattern support
    private def parse_f32_value : ScriptValue
      token = @current_token

      if token.type.keyword?
        kw = token.value
        case kw
        when "nan:canonical"
          advance
          return ScriptValue.f32_nan(NanPattern::Canonical)
        when "nan:arithmetic"
          advance
          return ScriptValue.f32_nan(NanPattern::Arithmetic)
        else
          # Handle NaN with payload: nan:0xNNNNNN or -nan:0xNNNNNN or +nan:0xNNNNNN
          if kw.includes?(":0x") && kw.includes?("nan")
            advance
            bits = parse_nan_payload_f32(kw)
            return ScriptValue.f32_bits(bits)
          end
        end
      end

      # Parse as regular float
      value = parse_f32
      ScriptValue.f32(value)
    end

    # Parse f64 value with NaN pattern support
    private def parse_f64_value : ScriptValue
      token = @current_token

      if token.type.keyword?
        kw = token.value
        case kw
        when "nan:canonical"
          advance
          return ScriptValue.f64_nan(NanPattern::Canonical)
        when "nan:arithmetic"
          advance
          return ScriptValue.f64_nan(NanPattern::Arithmetic)
        else
          # Handle NaN with payload: nan:0xNNNNNN or -nan:0xNNNNNN or +nan:0xNNNNNN
          if kw.includes?(":0x") && kw.includes?("nan")
            advance
            bits = parse_nan_payload_f64(kw)
            return ScriptValue.f64_bits(bits)
          end
        end
      end

      # Parse as regular float
      value = parse_f64
      ScriptValue.f64(value)
    end

    # Parse NaN with payload for f32: nan:0xNNNNNN or -nan:0xNNNNNN
    # The payload specifies the exact mantissa bits (23 bits for f32)
    # This can represent either quiet NaN (bit 22 set) or signaling NaN (bit 22 clear)
    private def parse_nan_payload_f32(kw : String) : UInt32
      negative = kw.starts_with?("-")
      # Extract the payload from after the ":"
      colon_pos = kw.index(':').not_nil!
      payload_str = kw[(colon_pos + 1)..].gsub("_", "")
      # Remove 0x prefix if present
      payload_str = payload_str[2..] if payload_str.starts_with?("0x") || payload_str.starts_with?("0X")
      payload = payload_str.to_u32(16)

      # f32 NaN: sign(1) + exponent(8, all 1s = 0xFF) + mantissa(23, non-zero)
      # The payload IS the mantissa bits directly
      base_nan = 0x7F800000_u32 | (payload & 0x7FFFFF_u32) # Exponent + payload (23 bits)
      negative ? (base_nan | 0x80000000_u32) : base_nan
    end

    # Parse NaN with payload for f64: nan:0xNNNNNN or -nan:0xNNNNNN
    # The payload specifies the exact mantissa bits (52 bits for f64)
    private def parse_nan_payload_f64(kw : String) : UInt64
      negative = kw.starts_with?("-")
      # Extract the payload from after the ":"
      colon_pos = kw.index(':').not_nil!
      payload_str = kw[(colon_pos + 1)..].gsub("_", "")
      # Remove 0x prefix if present
      payload_str = payload_str[2..] if payload_str.starts_with?("0x") || payload_str.starts_with?("0X")
      payload = payload_str.to_u64(16)

      # f64 NaN: sign(1) + exponent(11, all 1s = 0x7FF) + mantissa(52, non-zero)
      # The payload IS the mantissa bits directly
      base_nan = 0x7FF0000000000000_u64 | (payload & 0xFFFFFFFFFFFFF_u64) # Exponent + payload (52 bits)
      negative ? (base_nan | 0x8000000000000000_u64) : base_nan
    end

    # Parse (assert_return (action) expected...)
    private def parse_assert_return(loc : SourceLocation) : AssertReturnCommand
      expect_keyword("assert_return")

      expect_lparen
      action = parse_action_inner
      expect_rparen

      expected = [] of ScriptValue
      while current_is_lparen?
        expected << parse_value_literal
      end

      expect_rparen
      AssertReturnCommand.new(loc, action, expected)
    end

    # Parse (assert_trap (action) "message") or (assert_trap (module ...) "message")
    private def parse_assert_trap(loc : SourceLocation) : AssertTrapCommand
      expect_keyword("assert_trap")

      expect_lparen

      if peek_keyword == "module"
        # Module trap assertion
        module_cmd = parse_module_command(current_location)
        message = expect_string
        expect_rparen
        return AssertTrapCommand.new(loc, module_cmd, message)
      end

      # Action trap assertion
      action = parse_action_inner
      expect_rparen

      message = expect_string

      expect_rparen
      AssertTrapCommand.new(loc, action, message)
    end

    # Parse (assert_invalid (module ...) "message")
    private def parse_assert_invalid(loc : SourceLocation) : AssertInvalidCommand
      expect_keyword("assert_invalid")

      expect_lparen
      module_cmd = parse_module_command(current_location)
      message = expect_string

      expect_rparen
      AssertInvalidCommand.new(loc, module_cmd, message)
    end

    # Parse (assert_malformed (module ...) "message")
    private def parse_assert_malformed(loc : SourceLocation) : AssertMalformedCommand
      expect_keyword("assert_malformed")

      expect_lparen
      module_cmd = parse_module_command(current_location)
      message = expect_string

      expect_rparen
      AssertMalformedCommand.new(loc, module_cmd, message)
    end

    # Parse (assert_uninstantiable (module ...) "message")
    private def parse_assert_uninstantiable(loc : SourceLocation) : AssertUninstantiableCommand
      expect_keyword("assert_uninstantiable")

      expect_lparen
      module_cmd = parse_module_command(current_location)
      message = expect_string

      expect_rparen
      AssertUninstantiableCommand.new(loc, module_cmd, message)
    end

    # Parse (assert_unlinkable (module ...) "message")
    private def parse_assert_unlinkable(loc : SourceLocation) : AssertUnlinkableCommand
      expect_keyword("assert_unlinkable")

      expect_lparen
      module_cmd = parse_module_command(current_location)
      message = expect_string

      expect_rparen
      AssertUnlinkableCommand.new(loc, module_cmd, message)
    end

    # Parse (assert_exhaustion (action) "message")
    private def parse_assert_exhaustion(loc : SourceLocation) : AssertExhaustionCommand
      expect_keyword("assert_exhaustion")

      expect_lparen
      action = parse_action_inner
      expect_rparen

      message = expect_string

      expect_rparen
      AssertExhaustionCommand.new(loc, action, message)
    end

    # ============================================
    # Module parsing helpers (delegated from parse_wat_module_body)
    # These are simplified versions - full implementation should reuse Text::Parser
    # ============================================

    private def parse_type_def(mod : AST::Module, type_names : Hash(String, UInt32)) : Nil
      name = nil
      if current_is_identifier?
        name = consume_identifier
        type_names[name] = mod.types.size.to_u32
      end

      expect_lparen
      expect_keyword("func")

      func_type = parse_func_type
      mod.types << func_type

      expect_rparen
    end

    private def parse_func_type : Types::FuncType
      params = [] of Types::ValueType
      results = [] of Types::ValueType

      while !current_is_rparen?
        expect_lparen
        keyword = expect_keyword

        case keyword
        when "param"
          while !current_is_rparen?
            consume_identifier if current_is_identifier?
            params << parse_value_type
          end
        when "result"
          while !current_is_rparen?
            results << parse_value_type
          end
        else
          raise ParseError.new("Unexpected keyword in func type: #{keyword}", current_location)
        end

        expect_rparen
      end

      Types::FuncType.new(
        Types::ResultType.new(params),
        Types::ResultType.new(results)
      )
    end

    private def parse_import(mod : AST::Module, type_names : Hash(String, UInt32),
                             func_names : Hash(String, UInt32), table_names : Hash(String, UInt32),
                             memory_names : Hash(String, UInt32), global_names : Hash(String, UInt32)) : Nil
      module_name = expect_string
      import_name = expect_string

      expect_lparen
      kind_keyword = expect_keyword

      case kind_keyword
      when "func"
        name = nil
        if current_is_identifier?
          name = consume_identifier
          func_names[name] = mod.imports.size.to_u32
        end

        type_idx = if current_is_lparen?
                     peek = @lexer.peek_token
                     if peek.type.keyword? && peek.value == "type"
                       expect_lparen
                       expect_keyword("type")
                       idx = resolve_type_index(type_names)
                       expect_rparen
                       idx
                     else
                       func_type = parse_func_type
                       find_or_add_type(mod, func_type)
                     end
                   else
                     0_u32
                   end

        descriptor = AST::Import::FunctionImport.new(type_idx)
        import = AST::Import.new(module_name, import_name, AST::Import::ImportKind::Function, descriptor)
        mod.imports << import
      when "table"
        name = nil
        if current_is_identifier?
          name = consume_identifier
          table_names[name] = mod.tables.size.to_u32
        end
        table_type = parse_table_type
        descriptor = AST::Import::TableImport.new(table_type)
        import = AST::Import.new(module_name, import_name, AST::Import::ImportKind::Table, descriptor)
        mod.imports << import
      when "memory"
        name = nil
        if current_is_identifier?
          name = consume_identifier
          memory_names[name] = mod.memories.size.to_u32
        end
        mem_type = parse_mem_type
        descriptor = AST::Import::MemoryImport.new(mem_type)
        import = AST::Import.new(module_name, import_name, AST::Import::ImportKind::Memory, descriptor)
        mod.imports << import
      when "global"
        name = nil
        if current_is_identifier?
          name = consume_identifier
          global_names[name] = mod.globals.size.to_u32
        end
        global_type = parse_global_type
        descriptor = AST::Import::GlobalImport.new(global_type)
        import = AST::Import.new(module_name, import_name, AST::Import::ImportKind::Global, descriptor)
        mod.imports << import
      else
        raise ParseError.new("Unknown import kind: #{kind_keyword}", current_location)
      end

      expect_rparen
    end

    private def parse_func(mod : AST::Module, type_names : Hash(String, UInt32),
                           func_names : Hash(String, UInt32),
                           global_names : Hash(String, UInt32)) : Nil
      local_names = {} of String => UInt32

      name = nil
      if current_is_identifier?
        name = consume_identifier
        func_names[name] = (count_imported_functions(mod) + mod.functions.size).to_u32
      end

      # Handle inline exports
      exports = [] of String
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && peek.value == "export"
        expect_lparen
        expect_keyword("export")
        exports << expect_string
        expect_rparen
      end

      # Parse type
      type_idx : UInt32? = nil
      params = [] of Types::ValueType
      results = [] of Types::ValueType
      locals = [] of Types::ValueType

      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "type"
          expect_lparen
          expect_keyword("type")
          type_idx = resolve_type_index(type_names)
          expect_rparen
        end
      end

      # Parse params, results, locals
      param_count = 0_u32
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && (peek.value == "param" || peek.value == "result" || peek.value == "local")

        expect_lparen
        keyword = expect_keyword

        case keyword
        when "param"
          while !current_is_rparen?
            if current_is_identifier?
              param_name = consume_identifier
              local_names[param_name] = param_count
            end
            params << parse_value_type
            param_count += 1
          end
        when "result"
          while !current_is_rparen?
            results << parse_value_type
          end
        when "local"
          while !current_is_rparen?
            if current_is_identifier?
              local_name = consume_identifier
              local_names[local_name] = param_count + locals.size.to_u32
            end
            locals << parse_value_type
          end
        end

        expect_rparen
      end

      # If no explicit type, create one from params/results
      if type_idx.nil?
        func_type = Types::FuncType.new(Types::ResultType.new(params), Types::ResultType.new(results))
        type_idx = find_or_add_type(mod, func_type)
      end

      # Parse body
      label_names = [] of Hash(String, UInt32)
      body = [] of AST::Instruction
      until current_is_rparen?
        parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
      end

      func = AST::Function.new(type_idx, locals, body)
      mod.functions << func
      mod.function_types << type_idx

      # Add exports
      func_idx = (count_imported_functions(mod) + mod.functions.size - 1).to_u32
      exports.each do |export_name|
        export = AST::Export.new(export_name, Types::ExternalKind::Function, func_idx)
        mod.exports << export
      end
    end

    # Parse function header and capture body source for deferred parsing.
    # This enables two-pass parsing to handle forward function references.
    private def parse_func_header_and_capture_body(mod : AST::Module,
                                                   type_names : Hash(String, UInt32),
                                                   func_names : Hash(String, UInt32),
                                                   global_names : Hash(String, UInt32),
                                                   pending_bodies : Array(Tuple(Int32, Hash(String, UInt32), String))) : Nil
      local_names = {} of String => UInt32

      name = nil
      if current_is_identifier?
        name = consume_identifier
        func_names[name] = (count_imported_functions(mod) + mod.functions.size).to_u32
      end

      # Handle inline exports
      exports = [] of String
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && peek.value == "export"
        expect_lparen
        expect_keyword("export")
        exports << expect_string
        expect_rparen
      end

      # Parse type
      type_idx : UInt32? = nil

      # Check for inline import syntax: (func $name (import "mod" "name") ...)
      # This is an alternative syntax for imports
      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "import"
          expect_lparen
          expect_keyword("import")
          module_name = expect_string
          import_name = expect_string
          expect_rparen

          # Parse the rest as a function type for import
          import_type_idx = parse_inline_import_type(mod, type_names)

          descriptor = AST::Import::FunctionImport.new(import_type_idx)
          import = AST::Import.new(module_name, import_name, AST::Import::ImportKind::Function, descriptor)
          mod.imports << import

          # Add exports if any
          func_idx = (count_imported_functions(mod) - 1).to_u32
          exports.each do |export_name|
            export = AST::Export.new(export_name, Types::ExternalKind::Function, func_idx)
            mod.exports << export
          end
          return
        end
      end
      params = [] of Types::ValueType
      results = [] of Types::ValueType
      locals = [] of Types::ValueType

      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "type"
          expect_lparen
          expect_keyword("type")
          type_idx = resolve_type_index(type_names)
          expect_rparen
        end
      end

      # Parse params, results, locals
      param_count = 0_u32
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && (peek.value == "param" || peek.value == "result" || peek.value == "local")

        expect_lparen
        keyword = expect_keyword

        case keyword
        when "param"
          while !current_is_rparen?
            if current_is_identifier?
              param_name = consume_identifier
              local_names[param_name] = param_count
            end
            params << parse_value_type
            param_count += 1
          end
        when "result"
          while !current_is_rparen?
            results << parse_value_type
          end
        when "local"
          while !current_is_rparen?
            if current_is_identifier?
              local_name = consume_identifier
              local_names[local_name] = param_count + locals.size.to_u32
            end
            locals << parse_value_type
          end
        end

        expect_rparen
      end

      # If no explicit type, create one from params/results
      if type_idx.nil?
        func_type = Types::FuncType.new(Types::ResultType.new(params), Types::ResultType.new(results))
        type_idx = find_or_add_type(mod, func_type)
      end

      # Capture body source (everything until closing paren)
      # Record start position from current token location
      start_offset = @current_token.location.offset
      depth = 0
      until current_is_rparen? && depth == 0
        break if current_is_eof?
        if current_is_lparen?
          depth += 1
        elsif current_is_rparen?
          depth -= 1
          if depth < 0
            break
          end
        end
        advance
      end
      # End offset is current token's start (we haven't consumed the closing paren yet)
      end_offset = @current_token.location.offset
      body_source = @lexer.source[start_offset...end_offset]

      # Create function with empty body (will be filled in second pass)
      func = AST::Function.new(type_idx, locals, [] of AST::Instruction)
      mod.functions << func
      mod.function_types << type_idx
      func_idx = mod.functions.size - 1

      # Store pending body for second pass
      pending_bodies << {func_idx, local_names, body_source}

      # Add exports
      full_func_idx = (count_imported_functions(mod) + func_idx).to_u32
      exports.each do |export_name|
        export = AST::Export.new(export_name, Types::ExternalKind::Function, full_func_idx)
        mod.exports << export
      end
    end

    # Parse the type for an inline import (after the import clause)
    private def parse_inline_import_type(mod : AST::Module, type_names : Hash(String, UInt32)) : UInt32
      type_idx : UInt32? = nil
      params = [] of Types::ValueType
      results = [] of Types::ValueType

      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "type"
          expect_lparen
          expect_keyword("type")
          type_idx = resolve_type_index(type_names)
          expect_rparen
        end
      end

      # Parse params and results
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && (peek.value == "param" || peek.value == "result")

        expect_lparen
        keyword = expect_keyword

        case keyword
        when "param"
          while !current_is_rparen?
            consume_identifier if current_is_identifier?
            params << parse_value_type
          end
        when "result"
          while !current_is_rparen?
            results << parse_value_type
          end
        end

        expect_rparen
      end

      # If no explicit type, create one from params/results
      if type_idx.nil?
        func_type = Types::FuncType.new(Types::ResultType.new(params), Types::ResultType.new(results))
        type_idx = find_or_add_type(mod, func_type)
      end

      type_idx
    end

    # Parse a captured function body (second pass of two-pass parsing)
    private def parse_captured_func_body(mod : AST::Module,
                                         func_idx : Int32,
                                         local_names : Hash(String, UInt32),
                                         body_source : String,
                                         func_names : Hash(String, UInt32),
                                         global_names : Hash(String, UInt32),
                                         type_names : Hash(String, UInt32)) : Nil
      return if body_source.blank?

      # Save current parser state
      saved_lexer = @lexer
      saved_token = @current_token

      # Create a new lexer for the body source
      @lexer = Text::Lexer.new(body_source)
      @current_token = @lexer.next_token

      # Parse body using the new lexer
      label_names = [] of Hash(String, UInt32)
      body = [] of AST::Instruction

      until current_is_eof?
        parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
      end

      # Restore original parser state
      @lexer = saved_lexer
      @current_token = saved_token

      # Update function body
      mod.functions[func_idx] = AST::Function.new(
        mod.functions[func_idx].type_idx,
        mod.functions[func_idx].locals,
        body
      )
    end

    private def parse_table(mod : AST::Module, table_names : Hash(String, UInt32),
                            pending_elem_refs : Array(Tuple(Int32, Array(UInt32 | String)))) : Nil
      if current_is_identifier?
        name = consume_identifier
        table_names[name] = mod.tables.size.to_u32
      end

      # Handle inline export
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && peek.value == "export"
        expect_lparen
        expect_keyword("export")
        export_name = expect_string
        mod.exports << AST::Export.new(export_name, Types::ExternalKind::Table, mod.tables.size.to_u32)
        expect_rparen
      end

      # Check if this is the inline elem form: (table funcref (elem ...))
      if current_is_keyword? && (@current_token.value == "funcref" || @current_token.value == "externref")
        elem_type = parse_value_type

        # Parse inline elem segment
        if current_is_lparen?
          peek = @lexer.peek_token
          if peek.type.keyword? && peek.value == "elem"
            expect_lparen
            expect_keyword("elem")

            # Parse function references (defer name resolution to second pass)
            func_refs = [] of UInt32 | String
            while !current_is_rparen?
              if current_is_identifier?
                # Store name for deferred resolution
                func_refs << consume_identifier
              elsif current_is_integer?
                func_refs << parse_u32
              elsif current_is_lparen?
                # Could be (ref.func $name) or (item (ref.func $name))
                expect_lparen
                if current_is_keyword? && @current_token.value == "item"
                  expect_keyword("item")
                  expect_lparen
                end
                if current_is_keyword? && @current_token.value == "ref.func"
                  expect_keyword("ref.func")
                  if current_is_identifier?
                    # Store name for deferred resolution
                    func_refs << consume_identifier
                  else
                    func_refs << parse_u32
                  end
                end
                expect_rparen
                if current_is_rparen? && @lexer.peek_token.type.r_paren?
                  # Close the item wrapper if present
                end
              else
                break
              end
            end
            expect_rparen

            # Create table with size derived from elem segment
            size = func_refs.size.to_u32
            table_type = Types::TableType.new(Types::Limits.new(size, size), elem_type)
            mod.tables << table_type

            # Create elem segment with empty init (will be filled in second pass)
            table_idx = (mod.tables.size - 1).to_u32
            offset_expr = [AST::I32ConstInstruction.new(0_i32)] of AST::Instruction
            elem = AST::Element.new(
              mode: AST::Element::Mode::Active,
              table_idx: table_idx,
              offset: offset_expr,
              elem_type: elem_type,
              init: [] of Array(AST::Instruction)
            )
            elem_idx = mod.elements.size
            mod.elements << elem

            # Store pending refs for second pass resolution
            pending_elem_refs << {elem_idx, func_refs}
            return
          end
        end

        # Just funcref with no elem - need limits after all
        raise ParseError.new("Expected limits or (elem ...) after element type", current_location)
      end

      # Standard form: limits then type
      table_type = parse_table_type
      mod.tables << table_type
    end

    private def parse_memory(mod : AST::Module, memory_names : Hash(String, UInt32)) : Nil
      if current_is_identifier?
        name = consume_identifier
        memory_names[name] = mod.memories.size.to_u32
      end

      # Handle inline export
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && peek.value == "export"
        expect_lparen
        expect_keyword("export")
        export_name = expect_string
        mod.exports << AST::Export.new(export_name, Types::ExternalKind::Memory, mod.memories.size.to_u32)
        expect_rparen
      end

      # Handle inline data syntax: (memory (data "..."))
      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "data"
          expect_lparen
          expect_keyword("data")

          # Parse data strings
          data_parts = [] of Bytes
          while current_is_string?
            str = expect_string
            data_parts << decode_binary_string(str)
          end
          expect_rparen

          # Concatenate all parts
          total_size = data_parts.sum(&.size)
          data_bytes = Bytes.new(total_size)
          pos = 0
          data_parts.each do |part|
            part.copy_to(data_bytes + pos)
            pos += part.size
          end

          # Calculate required memory pages (64KB per page)
          pages = ((total_size + 65535) // 65536).to_u32
          pages = 1_u32 if pages == 0 # At least one page

          mem_type = Types::MemType.new(Types::Limits.new(pages, pages))
          mod.memories << mem_type

          # Create data segment for initialization
          mem_idx = (mod.memories.size - 1).to_u32
          offset_expr = [AST::I32ConstInstruction.new(0_i32)] of AST::Instruction
          data = AST::Data.new(
            AST::Data::Mode::Active,
            mem_idx,
            offset_expr,
            data_bytes
          )
          mod.data << data
          return
        end
      end

      mem_type = parse_mem_type
      mod.memories << mem_type
    end

    private def parse_global(mod : AST::Module, global_names : Hash(String, UInt32)) : Nil
      if current_is_identifier?
        name = consume_identifier
        global_names[name] = (count_imported_globals(mod) + mod.globals.size).to_u32
      end

      # Handle inline export or inline import
      while current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "export"
          expect_lparen
          expect_keyword("export")
          export_name = expect_string
          global_idx = (count_imported_globals(mod) + mod.globals.size).to_u32
          mod.exports << AST::Export.new(export_name, Types::ExternalKind::Global, global_idx)
          expect_rparen
        elsif peek.type.keyword? && peek.value == "import"
          # Inline import: (global (import "module" "name") type)
          expect_lparen
          expect_keyword("import")
          mod_name = expect_string
          field_name = expect_string
          expect_rparen

          global_type = parse_global_type
          import_desc = AST::Import::GlobalImport.new(global_type)
          import = AST::Import.new(mod_name, field_name, AST::Import::ImportKind::Global, import_desc)
          mod.imports << import
          return # Import replaces the global definition
        else
          break
        end
      end

      global_type = parse_global_type

      # Parse init expression
      local_names = {} of String => UInt32
      label_names = [] of Hash(String, UInt32)
      func_names = {} of String => UInt32
      init = [] of AST::Instruction
      until current_is_rparen?
        init << parse_instruction(local_names, label_names, func_names)
      end

      global = AST::Global.new(global_type, init)
      mod.globals << global
    end

    private def parse_export(mod : AST::Module, func_names : Hash(String, UInt32),
                             table_names : Hash(String, UInt32), memory_names : Hash(String, UInt32),
                             global_names : Hash(String, UInt32),
                             pending_exports : Array(Tuple(String, Types::ExternalKind, UInt32 | String))) : Nil
      name = expect_string

      expect_lparen
      kind_keyword = expect_keyword

      kind = case kind_keyword
             when "func"   then Types::ExternalKind::Function
             when "table"  then Types::ExternalKind::Table
             when "memory" then Types::ExternalKind::Memory
             when "global" then Types::ExternalKind::Global
             else               raise ParseError.new("Unknown export kind: #{kind_keyword}", current_location)
             end

      # Parse the index - could be numeric or a forward reference to a named item
      index_or_name : UInt32 | String = if current_is_identifier?
        consume_identifier
      else
        parse_u32
      end
      expect_rparen

      # Store for deferred resolution (handles forward references)
      pending_exports << {name, kind, index_or_name}
    end

    private def parse_start(mod : AST::Module, func_names : Hash(String, UInt32)) : Nil
      func_idx = resolve_func_index(func_names, mod)
      mod.start = func_idx
    end

    private def parse_elem(mod : AST::Module, table_names : Hash(String, UInt32),
                           pending_elem_refs : Array(Tuple(Int32, Array(UInt32 | String)))) : Nil
      table_idx : UInt32? = 0_u32
      mode = AST::Element::Mode::Active

      # Check for 'declare' keyword (declarative element segment)
      if current_is_keyword? && @current_token.value == "declare"
        advance
        mode = AST::Element::Mode::Declarative
        table_idx = nil
      end

      # Check for (table n)
      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "table"
          expect_lparen
          expect_keyword("table")
          table_idx = resolve_table_index(table_names)
          expect_rparen
        end
      end

      # Parse offset (offset expressions are constant, so use empty func_names)
      local_names = {} of String => UInt32
      label_names = [] of Hash(String, UInt32)
      empty_func_names = {} of String => UInt32
      offset : Array(AST::Instruction)? = nil
      if mode == AST::Element::Mode::Active && current_is_lparen?
        offset = [] of AST::Instruction
        expect_lparen
        until current_is_rparen?
          offset << parse_instruction(local_names, label_names, empty_func_names)
        end
        expect_rparen
      end

      # Expect 'func' keyword
      if current_is_keyword? && @current_token.value == "func"
        advance
      end

      # Parse function references (defer name resolution to second pass)
      func_refs = [] of UInt32 | String
      until current_is_rparen?
        if current_is_identifier?
          func_refs << consume_identifier
        else
          func_refs << parse_u32
        end
      end

      # Create elem segment with empty init (will be filled in second pass)
      elem = AST::Element.new(
        mode,
        table_idx,
        offset,
        Types::ValueType::FuncRef,
        [] of Array(AST::Instruction)
      )
      elem_idx = mod.elements.size
      mod.elements << elem

      # Store pending refs for second pass resolution
      pending_elem_refs << {elem_idx, func_refs}
    end

    private def parse_data(mod : AST::Module, memory_names : Hash(String, UInt32)) : Nil
      local_names = {} of String => UInt32
      label_names = [] of Hash(String, UInt32)
      func_names = {} of String => UInt32
      offset : Array(AST::Instruction)? = nil

      # Optional name for data segment
      if current_is_identifier?
        _name = consume_identifier # Name is not stored in AST currently
      end

      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "offset"
          expect_lparen
          expect_keyword("offset")
          offset = [] of AST::Instruction
          until current_is_rparen?
            offset << parse_instruction(local_names, label_names, func_names)
          end
          expect_rparen
        elsif peek.type.keyword? && peek.value == "memory"
          expect_lparen
          expect_keyword("memory")
          _mem_idx = resolve_memory_index(memory_names)
          expect_rparen
          # Then parse offset (may be explicit (offset ...) or inline instruction)
          if current_is_lparen?
            peek2 = @lexer.peek_token
            if peek2.type.keyword? && peek2.value == "offset"
              # Explicit offset: (offset (i32.const N))
              expect_lparen
              expect_keyword("offset")
              offset = [] of AST::Instruction
              until current_is_rparen?
                offset << parse_instruction(local_names, label_names, func_names)
              end
              expect_rparen
            else
              # Inline offset: (i32.const N)
              offset = [] of AST::Instruction
              expect_lparen
              until current_is_rparen?
                offset << parse_instruction(local_names, label_names, func_names)
              end
              expect_rparen
            end
          end
        else
          # Inline offset
          offset = [] of AST::Instruction
          expect_lparen
          until current_is_rparen?
            offset << parse_instruction(local_names, label_names, func_names)
          end
          expect_rparen
        end
      end

      # Parse data strings (use decode_binary_string to handle bytes > 127 correctly)
      data_parts = [] of Bytes
      while current_is_string?
        str = expect_string
        data_parts << decode_binary_string(str)
      end

      total_size = data_parts.sum(&.size)
      data_bytes = Bytes.new(total_size)
      pos = 0
      data_parts.each do |part|
        part.copy_to(data_bytes + pos)
        pos += part.size
      end

      data = AST::Data.new(
        AST::Data::Mode::Active,
        0_u32,
        offset,
        data_bytes
      )
      mod.data << data
    end

    # ============================================
    # Instruction parsing
    # ============================================

    # Parses one or more instructions and appends them to the body array.
    # Handles folded (S-expression) forms like (i32.add (local.get $x) (local.get $y))
    # which expand to: local.get $x, local.get $y, i32.add
    private def parse_instructions_into(body : Array(AST::Instruction),
                                        local_names : Hash(String, UInt32),
                                        label_names : Array(Hash(String, UInt32)),
                                        func_names : Hash(String, UInt32),
                                        global_names : Hash(String, UInt32) = {} of String => UInt32,
                                        type_names : Hash(String, UInt32) = {} of String => UInt32) : Nil
      if current_is_lparen?
        expect_lparen
        if current_is_keyword?
          keyword = consume_keyword

          if opcode = AST::Opcode.from_name(keyword)
            # Folded instruction: parse operands first, then the main instruction
            parse_folded_instruction_for_opcode(opcode, body, local_names, label_names, func_names, global_names, type_names)
          elsif fc_opcode = AST::FcOpcode.from_name(keyword)
            parse_folded_instruction_for_fc_opcode(fc_opcode, body, local_names, label_names, func_names, global_names, type_names)
          elsif simd_opcode = AST::SimdOpcode.from_name(keyword)
            parse_folded_instruction_for_simd_opcode(simd_opcode, body, local_names, label_names, func_names, global_names, type_names)
          else
            raise ParseError.new("Unknown instruction: #{keyword}", current_location)
          end
        else
          raise ParseError.new("Expected instruction keyword after '('", current_location)
        end
        expect_rparen
      elsif current_is_keyword?
        keyword = consume_keyword

        if opcode = AST::Opcode.from_name(keyword)
          body << parse_instruction_for_opcode(opcode, local_names, label_names, func_names)
        elsif fc_opcode = AST::FcOpcode.from_name(keyword)
          body << parse_instruction_for_fc_opcode(fc_opcode)
        elsif simd_opcode = AST::SimdOpcode.from_name(keyword)
          body << parse_instruction_for_simd_opcode(simd_opcode)
        else
          raise ParseError.new("Unknown instruction: #{keyword}", current_location)
        end
      else
        raise ParseError.new("Expected instruction, got #{@current_token.type}", current_location)
      end
    end

    # Legacy single-instruction parse (for places that expect exactly one instruction)
    private def parse_instruction(local_names : Hash(String, UInt32),
                                  label_names : Array(Hash(String, UInt32)),
                                  func_names : Hash(String, UInt32)) : AST::Instruction
      # For backward compatibility - parse into temp array and return first
      temp = [] of AST::Instruction
      parse_instructions_into(temp, local_names, label_names, func_names)
      raise ParseError.new("Expected single instruction", current_location) if temp.empty?
      # Note: this drops any additional instructions from folded forms
      # which is incorrect but maintains API compatibility
      temp.first
    end

    # Parse folded instruction: (opcode operand1 operand2 ...) -> operand1, operand2, ..., opcode
    private def parse_folded_instruction_for_opcode(opcode : AST::Opcode,
                                                    body : Array(AST::Instruction),
                                                    local_names : Hash(String, UInt32),
                                                    label_names : Array(Hash(String, UInt32)),
                                                    func_names : Hash(String, UInt32),
                                                    global_names : Hash(String, UInt32),
                                                    type_names : Hash(String, UInt32)) : Nil
      case opcode
      when .unreachable?, .nop?, .return?, .drop?, .select?,
           .i32_eqz?, .i32_eq?, .i32_ne?, .i32_lt_s?, .i32_lt_u?, .i32_gt_s?, .i32_gt_u?, .i32_le_s?, .i32_le_u?, .i32_ge_s?, .i32_ge_u?,
           .i64_eqz?, .i64_eq?, .i64_ne?, .i64_lt_s?, .i64_lt_u?, .i64_gt_s?, .i64_gt_u?, .i64_le_s?, .i64_le_u?, .i64_ge_s?, .i64_ge_u?,
           .f32_eq?, .f32_ne?, .f32_lt?, .f32_gt?, .f32_le?, .f32_ge?,
           .f64_eq?, .f64_ne?, .f64_lt?, .f64_gt?, .f64_le?, .f64_ge?,
           .i32_clz?, .i32_ctz?, .i32_popcnt?, .i32_add?, .i32_sub?, .i32_mul?, .i32_div_s?, .i32_div_u?, .i32_rem_s?, .i32_rem_u?,
           .i32_and?, .i32_or?, .i32_xor?, .i32_shl?, .i32_shr_s?, .i32_shr_u?, .i32_rotl?, .i32_rotr?,
           .i64_clz?, .i64_ctz?, .i64_popcnt?, .i64_add?, .i64_sub?, .i64_mul?, .i64_div_s?, .i64_div_u?, .i64_rem_s?, .i64_rem_u?,
           .i64_and?, .i64_or?, .i64_xor?, .i64_shl?, .i64_shr_s?, .i64_shr_u?, .i64_rotl?, .i64_rotr?,
           .f32_abs?, .f32_neg?, .f32_ceil?, .f32_floor?, .f32_trunc?, .f32_nearest?, .f32_sqrt?,
           .f32_add?, .f32_sub?, .f32_mul?, .f32_div?, .f32_min?, .f32_max?, .f32_copysign?,
           .f64_abs?, .f64_neg?, .f64_ceil?, .f64_floor?, .f64_trunc?, .f64_nearest?, .f64_sqrt?,
           .f64_add?, .f64_sub?, .f64_mul?, .f64_div?, .f64_min?, .f64_max?, .f64_copysign?,
           .i32_wrap_i64?, .i32_trunc_f32_s?, .i32_trunc_f32_u?, .i32_trunc_f64_s?, .i32_trunc_f64_u?,
           .i64_extend_i32_s?, .i64_extend_i32_u?, .i64_trunc_f32_s?, .i64_trunc_f32_u?, .i64_trunc_f64_s?, .i64_trunc_f64_u?,
           .f32_convert_i32_s?, .f32_convert_i32_u?, .f32_convert_i64_s?, .f32_convert_i64_u?, .f32_demote_f64?,
           .f64_convert_i32_s?, .f64_convert_i32_u?, .f64_convert_i64_s?, .f64_convert_i64_u?, .f64_promote_f32?,
           .i32_reinterpret_f32?, .i64_reinterpret_f64?, .f32_reinterpret_i32?, .f64_reinterpret_i64?,
           .i32_extend8_s?, .i32_extend16_s?, .i64_extend8_s?, .i64_extend16_s?, .i64_extend32_s?,
           .ref_is_null?
        # Simple instructions: parse any folded operands first
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::SimpleInstruction.new(opcode)
      when .block?, .loop?
        parse_folded_block_instruction(opcode, body, local_names, label_names, func_names, global_names, type_names)
      when .if?
        parse_folded_if_instruction(body, local_names, label_names, func_names, global_names, type_names)
      when .br?, .br_if?
        # Parse label index first, then folded operands
        label_idx = resolve_label_index(label_names)
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::BrInstruction.new(opcode, label_idx)
      when .br_table?
        # Parse label indices first, then folded operands
        labels = [] of UInt32
        while current_is_integer? || current_is_identifier?
          labels << resolve_label_index(label_names)
        end
        raise ParseError.new("br_table requires at least one label", current_location) if labels.empty?
        default_label = labels.pop
        # Now parse folded operands
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::BrTableInstruction.new(labels, default_label)
      when .call?
        # Parse func index first, then folded operands
        func_idx = parse_func_index(func_names)
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::CallInstruction.new(func_idx)
      when .call_indirect?
        # call_indirect has: (call_indirect (type $t) operands...)
        # or: (call_indirect $table (type $t) operands...)
        # or: (call_indirect (param T*) (result T*) operands...)
        # Parse type annotation first, then operands
        table_idx = 0_u32
        type_idx : UInt32? = nil
        inline_params = [] of Types::ValueType
        inline_results = [] of Types::ValueType

        # Check for optional table identifier (multi-table syntax)
        if current_is_identifier?
          table_name = consume_identifier
          if table_names_map = @current_table_names
            table_idx = table_names_map[table_name]? || raise ParseError.new("Unknown table: #{table_name}", current_location)
          else
            raise ParseError.new("Cannot resolve table name without module context", current_location)
          end
        end

        # Parse type and/or param/result annotations
        while current_is_lparen?
          peek = @lexer.peek_token
          break unless peek.type.keyword?
          kw = peek.value
          break unless kw == "type" || kw == "param" || kw == "result"

          expect_lparen
          case expect_keyword
          when "type"
            type_idx = resolve_type_index(type_names)
          when "param"
            while !current_is_rparen?
              consume_identifier if current_is_identifier? # Skip named params
              inline_params << parse_value_type
            end
          when "result"
            while !current_is_rparen?
              inline_results << parse_value_type
            end
          end
          expect_rparen
        end

        # If no explicit type but have inline params/results, create one
        if type_idx.nil? && (!inline_params.empty? || !inline_results.empty?)
          func_type = Types::FuncType.new(
            Types::ResultType.new(inline_params),
            Types::ResultType.new(inline_results)
          )
          if mod = @current_module
            type_idx = find_or_add_type(mod, func_type)
          else
            raise ParseError.new("Cannot create inline type without module context", current_location)
          end
        end

        # Now parse folded operands
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end

        body << AST::CallIndirectInstruction.new(type_idx || 0_u32, table_idx)
      when .return_call?
        func_idx = parse_func_index(func_names)
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::ReturnCallInstruction.new(func_idx)
      when .return_call_indirect?
        rc_table_idx = 0_u32
        if current_is_integer?
          rc_table_idx = parse_u32
        elsif current_is_identifier?
          _tname = consume_identifier
        end
        rc_type_idx : UInt32? = nil
        rc_inline_params = [] of Types::ValueType
        rc_inline_results = [] of Types::ValueType
        while current_is_lparen?
          peek = @lexer.peek_token
          break unless peek.type.keyword? && (peek.value == "type" || peek.value == "param" || peek.value == "result")
          expect_lparen
          kw = expect_keyword
          case kw
          when "type"
            rc_type_idx = resolve_type_index(type_names)
          when "param"
            consume_identifier if current_is_identifier?
            while !current_is_rparen?
              rc_inline_params << parse_value_type
            end
          when "result"
            while !current_is_rparen?
              rc_inline_results << parse_value_type
            end
          end
          expect_rparen
        end
        if rc_type_idx.nil? && (!rc_inline_params.empty? || !rc_inline_results.empty?)
          func_type = Types::FuncType.new(Types::ResultType.new(rc_inline_params), Types::ResultType.new(rc_inline_results))
          if mod = @current_module
            rc_type_idx = find_or_add_type(mod, func_type)
          end
        end
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::ReturnCallIndirectInstruction.new(rc_type_idx || 0_u32, rc_table_idx)
      when .call_ref?, .return_call_ref?
        cr_type_idx = resolve_type_index(type_names)
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << (opcode.call_ref? ? AST::CallRefInstruction.new(cr_type_idx) : AST::ReturnCallRefInstruction.new(cr_type_idx))
      when .br_on_null?, .br_on_non_null?
        label_idx = resolve_label_index(label_names)
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::BrOnNullInstruction.new(opcode, label_idx)
      when .throw?
        tag_idx = parse_u32
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::ThrowInstruction.new(tag_idx)
      when .throw_ref?, .ref_eq?, .ref_as_non_null?
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::SimpleInstruction.new(opcode)
      when .local_get?, .local_set?, .local_tee?
        local_idx = parse_local_index(local_names)
        # Parse folded operands after index (for set/tee)
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::VarInstruction.new(opcode, local_idx)
      when .global_get?, .global_set?
        global_idx = parse_global_index(global_names)
        # Parse folded operands after index (for set)
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::VarInstruction.new(opcode, global_idx)
      when .i32_load?, .i64_load?, .f32_load?, .f64_load?,
           .i32_load8_s?, .i32_load8_u?, .i32_load16_s?, .i32_load16_u?,
           .i64_load8_s?, .i64_load8_u?, .i64_load16_s?, .i64_load16_u?, .i64_load32_s?, .i64_load32_u?,
           .i32_store?, .i64_store?, .f32_store?, .f64_store?,
           .i32_store8?, .i32_store16?, .i64_store8?, .i64_store16?, .i64_store32?
        memarg = parse_memarg
        # Parse folded operands after memarg
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::MemoryInstruction.new(opcode, memarg)
      when .memory_size?, .memory_grow?
        # Parse folded operands
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::MemorySizeGrowInstruction.new(opcode)
      when .i32_const?
        value = parse_i32
        body << AST::I32ConstInstruction.new(value)
      when .i64_const?
        value = parse_i64
        body << AST::I64ConstInstruction.new(value)
      when .f32_const?
        value = parse_f32
        body << AST::F32ConstInstruction.new(value)
      when .f64_const?
        value = parse_f64
        body << AST::F64ConstInstruction.new(value)
      when .ref_null?
        ref_type = parse_value_type
        body << AST::RefNullInstruction.new(ref_type)
      when .ref_func?
        func_idx = parse_func_index(func_names)
        body << AST::RefFuncInstruction.new(func_idx)
      when .table_get?, .table_set?
        table_idx = parse_table_index
        # Parse folded operands
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::TableInstruction.new(opcode, table_idx)
      else
        raise ParseError.new("Unhandled folded opcode: #{opcode}", current_location)
      end
    end

    # Parse folded FC-prefixed instruction
    private def parse_folded_instruction_for_fc_opcode(fc_opcode : AST::FcOpcode,
                                                       body : Array(AST::Instruction),
                                                       local_names : Hash(String, UInt32),
                                                       label_names : Array(Hash(String, UInt32)),
                                                       func_names : Hash(String, UInt32),
                                                       global_names : Hash(String, UInt32),
                                                       type_names : Hash(String, UInt32)) : Nil
      case fc_opcode
      when .i32_trunc_sat_f32_s?, .i32_trunc_sat_f32_u?, .i32_trunc_sat_f64_s?, .i32_trunc_sat_f64_u?,
           .i64_trunc_sat_f32_s?, .i64_trunc_sat_f32_u?, .i64_trunc_sat_f64_s?, .i64_trunc_sat_f64_u?
        # Parse folded operands first
        while current_is_lparen?
          parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
        end
        body << AST::FcInstruction.new(fc_opcode)
      when .memory_init?
        data_idx = parse_u32
        body << AST::MemoryInitInstruction.new(data_idx)
      when .data_drop?
        data_idx = parse_u32
        body << AST::DataDropInstruction.new(data_idx)
      when .memory_copy?
        body << AST::FcInstruction.new(fc_opcode)
      when .memory_fill?
        body << AST::FcInstruction.new(fc_opcode)
      when .table_init?
        elem_idx = parse_u32
        table_idx = 0_u32
        if current_is_integer?
          table_idx = parse_u32
        end
        body << AST::TableInitInstruction.new(elem_idx, table_idx)
      when .elem_drop?
        elem_idx = parse_u32
        body << AST::ElemDropInstruction.new(elem_idx)
      when .table_copy?
        dst_table = 0_u32
        src_table = 0_u32
        if current_is_integer?
          dst_table = parse_u32
          if current_is_integer?
            src_table = parse_u32
          end
        end
        body << AST::TableCopyInstruction.new(dst_table, src_table)
      when .table_grow?
        table_idx = 0_u32
        if current_is_integer?
          table_idx = parse_u32
        end
        body << AST::TableGrowInstruction.new(table_idx)
      when .table_size?
        table_idx = 0_u32
        if current_is_integer?
          table_idx = parse_u32
        end
        body << AST::TableSizeInstruction.new(table_idx)
      when .table_fill?
        table_idx = 0_u32
        if current_is_integer?
          table_idx = parse_u32
        end
        body << AST::TableFillInstruction.new(table_idx)
      else
        raise ParseError.new("Unhandled folded FC opcode: #{fc_opcode}", current_location)
      end
    end

    # Parse folded block/loop instruction
    private def parse_folded_block_instruction(opcode : AST::Opcode,
                                               body : Array(AST::Instruction),
                                               local_names : Hash(String, UInt32),
                                               label_names : Array(Hash(String, UInt32)),
                                               func_names : Hash(String, UInt32),
                                               global_names : Hash(String, UInt32),
                                               type_names : Hash(String, UInt32)) : Nil
      # Parse optional label
      label_name = if current_is_identifier?
                     consume_identifier
                   else
                     nil
                   end

      # Parse optional block type annotations (type, param, result)
      block_type = parse_block_type(type_names)

      # Skip any additional (param ...) and (result ...) annotations after type
      # These can appear after (type $x) to provide explicit type info
      while current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && (peek.value == "param" || peek.value == "result")
          skip_balanced_parens
        else
          break
        end
      end

      # Create new label scope
      label_scope = {} of String => UInt32
      if label_name
        label_scope[label_name] = 0_u32
      end
      label_names.unshift(label_scope)

      # Parse block body
      block_body = [] of AST::Instruction
      until current_is_rparen?
        parse_instructions_into(block_body, local_names, label_names, func_names, global_names, type_names)
      end

      label_names.shift

      body << AST::BlockInstruction.new(opcode, block_type, block_body)
    end

    # Parse folded if instruction
    private def parse_folded_if_instruction(body : Array(AST::Instruction),
                                            local_names : Hash(String, UInt32),
                                            label_names : Array(Hash(String, UInt32)),
                                            func_names : Hash(String, UInt32),
                                            global_names : Hash(String, UInt32),
                                            type_names : Hash(String, UInt32)) : Nil
      # Parse optional label
      label_name = if current_is_identifier?
                     consume_identifier
                   else
                     nil
                   end

      # Parse optional block type annotations (type, param, result)
      block_type = parse_block_type(type_names)

      # Skip any additional (param ...) and (result ...) annotations after type
      while current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && (peek.value == "param" || peek.value == "result")
          skip_balanced_parens
        else
          break
        end
      end

      # Create new label scope
      label_scope = {} of String => UInt32
      if label_name
        label_scope[label_name] = 0_u32
      end
      label_names.unshift(label_scope)

      # Parse condition (folded operands before then/else)
      while current_is_lparen? && !peek_keyword?("then")
        parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
      end

      # Parse then block
      then_body = [] of AST::Instruction
      if current_is_lparen? && peek_keyword?("then")
        expect_lparen
        expect_keyword("then")
        until current_is_rparen?
          parse_instructions_into(then_body, local_names, label_names, func_names, global_names, type_names)
        end
        expect_rparen
      end

      # Parse else block (optional)
      else_body = [] of AST::Instruction
      if current_is_lparen? && peek_keyword?("else")
        expect_lparen
        expect_keyword("else")
        until current_is_rparen?
          parse_instructions_into(else_body, local_names, label_names, func_names, global_names, type_names)
        end
        expect_rparen
      end

      label_names.shift

      body << AST::IfInstruction.new(block_type, then_body, else_body)
    end

    # Check if next token after lparen is a specific keyword
    private def peek_keyword?(keyword : String) : Bool
      return false unless current_is_lparen?
      # Use lexer's peek_token to look ahead
      peeked = @lexer.peek_token
      peeked.type.keyword? && peeked.value == keyword
    end

    private def parse_instruction_for_opcode(opcode : AST::Opcode,
                                             local_names : Hash(String, UInt32),
                                             label_names : Array(Hash(String, UInt32)),
                                             func_names : Hash(String, UInt32)) : AST::Instruction
      case opcode
      when .unreachable?, .nop?, .return?, .drop?, .select?,
           .i32_eqz?, .i32_eq?, .i32_ne?, .i32_lt_s?, .i32_lt_u?, .i32_gt_s?, .i32_gt_u?, .i32_le_s?, .i32_le_u?, .i32_ge_s?, .i32_ge_u?,
           .i64_eqz?, .i64_eq?, .i64_ne?, .i64_lt_s?, .i64_lt_u?, .i64_gt_s?, .i64_gt_u?, .i64_le_s?, .i64_le_u?, .i64_ge_s?, .i64_ge_u?,
           .f32_eq?, .f32_ne?, .f32_lt?, .f32_gt?, .f32_le?, .f32_ge?,
           .f64_eq?, .f64_ne?, .f64_lt?, .f64_gt?, .f64_le?, .f64_ge?,
           .i32_clz?, .i32_ctz?, .i32_popcnt?, .i32_add?, .i32_sub?, .i32_mul?, .i32_div_s?, .i32_div_u?, .i32_rem_s?, .i32_rem_u?,
           .i32_and?, .i32_or?, .i32_xor?, .i32_shl?, .i32_shr_s?, .i32_shr_u?, .i32_rotl?, .i32_rotr?,
           .i64_clz?, .i64_ctz?, .i64_popcnt?, .i64_add?, .i64_sub?, .i64_mul?, .i64_div_s?, .i64_div_u?, .i64_rem_s?, .i64_rem_u?,
           .i64_and?, .i64_or?, .i64_xor?, .i64_shl?, .i64_shr_s?, .i64_shr_u?, .i64_rotl?, .i64_rotr?,
           .f32_abs?, .f32_neg?, .f32_ceil?, .f32_floor?, .f32_trunc?, .f32_nearest?, .f32_sqrt?,
           .f32_add?, .f32_sub?, .f32_mul?, .f32_div?, .f32_min?, .f32_max?, .f32_copysign?,
           .f64_abs?, .f64_neg?, .f64_ceil?, .f64_floor?, .f64_trunc?, .f64_nearest?, .f64_sqrt?,
           .f64_add?, .f64_sub?, .f64_mul?, .f64_div?, .f64_min?, .f64_max?, .f64_copysign?,
           .i32_wrap_i64?, .i32_trunc_f32_s?, .i32_trunc_f32_u?, .i32_trunc_f64_s?, .i32_trunc_f64_u?,
           .i64_extend_i32_s?, .i64_extend_i32_u?, .i64_trunc_f32_s?, .i64_trunc_f32_u?, .i64_trunc_f64_s?, .i64_trunc_f64_u?,
           .f32_convert_i32_s?, .f32_convert_i32_u?, .f32_convert_i64_s?, .f32_convert_i64_u?, .f32_demote_f64?,
           .f64_convert_i32_s?, .f64_convert_i32_u?, .f64_convert_i64_s?, .f64_convert_i64_u?, .f64_promote_f32?,
           .i32_reinterpret_f32?, .i64_reinterpret_f64?, .f32_reinterpret_i32?, .f64_reinterpret_i64?,
           .i32_extend8_s?, .i32_extend16_s?, .i64_extend8_s?, .i64_extend16_s?, .i64_extend32_s?,
           .ref_is_null?
        AST::SimpleInstruction.new(opcode)
      when .block?, .loop?
        parse_block_instruction(opcode, local_names, label_names, func_names)
      when .if?
        parse_if_instruction(local_names, label_names, func_names)
      when .br?, .br_if?
        label_idx = resolve_label_index(label_names)
        AST::BrInstruction.new(opcode, label_idx)
      when .br_table?
        labels = [] of UInt32
        while current_is_integer? || current_is_identifier?
          labels << resolve_label_index(label_names)
        end
        default_label = labels.pop
        AST::BrTableInstruction.new(labels, default_label)
      when .call?
        func_idx = parse_func_index(func_names)
        AST::CallInstruction.new(func_idx)
      when .return_call?
        func_idx = parse_func_index(func_names)
        AST::ReturnCallInstruction.new(func_idx)
      when .return_call_indirect?
        table_idx = 0_u32
        type_idx = 0_u32
        inline_params = [] of Types::ValueType
        inline_results = [] of Types::ValueType
        if current_is_integer?
          table_idx = parse_u32
        elsif current_is_identifier?
          consume_identifier
        end
        while current_is_lparen?
          peek = @lexer.peek_token
          break unless peek.type.keyword? && (peek.value == "type" || peek.value == "param" || peek.value == "result")
          expect_lparen
          case expect_keyword
          when "type"
            type_idx = current_is_identifier? ? (consume_identifier; 0_u32) : parse_u32
          when "param"
            while !current_is_rparen?
              consume_identifier if current_is_identifier?
              inline_params << parse_value_type
            end
          when "result"
            while !current_is_rparen?
              inline_results << parse_value_type
            end
          end
          expect_rparen
        end
        if type_idx == 0_u32 && (!inline_params.empty? || !inline_results.empty?)
          if mod = @current_module
            type_idx = find_or_add_type(mod, Types::FuncType.new(Types::ResultType.new(inline_params), Types::ResultType.new(inline_results)))
          end
        end
        AST::ReturnCallIndirectInstruction.new(type_idx, table_idx)
      when .call_ref?, .return_call_ref?
        type_idx = current_is_identifier? ? (consume_identifier; 0_u32) : parse_u32
        opcode.call_ref? ? AST::CallRefInstruction.new(type_idx) : AST::ReturnCallRefInstruction.new(type_idx)
      when .br_on_null?, .br_on_non_null?
        label_idx = resolve_label_index(label_names)
        AST::BrOnNullInstruction.new(opcode, label_idx)
      when .throw?
        AST::ThrowInstruction.new(parse_u32)
      when .throw_ref?, .ref_eq?, .ref_as_non_null?
        AST::SimpleInstruction.new(opcode)
      when .call_indirect?
        # Non-folded call_indirect: call_indirect or call_indirect (type $t) or call_indirect (result T*)
        table_idx = 0_u32
        type_idx = 0_u32
        inline_params = [] of Types::ValueType
        inline_results = [] of Types::ValueType

        # Parse table index if present (numeric)
        if current_is_integer?
          table_idx = parse_u32
        end

        # Parse optional type/param/result annotations
        while current_is_lparen?
          peek = @lexer.peek_token
          break unless peek.type.keyword?
          kw = peek.value
          break unless kw == "type" || kw == "param" || kw == "result"

          expect_lparen
          case expect_keyword
          when "type"
            # Type can be numeric index or named type (e.g., $proc)
            if current_is_identifier?
              # Skip the named type reference - we'll need proper type name resolution
              # For now, use 0 as placeholder since this is non-folded call_indirect
              consume_identifier
              type_idx = 0_u32
            else
              type_idx = parse_u32
            end
          when "param"
            while !current_is_rparen?
              consume_identifier if current_is_identifier?
              inline_params << parse_value_type
            end
          when "result"
            while !current_is_rparen?
              inline_results << parse_value_type
            end
          end
          expect_rparen
        end

        # If no explicit type but have inline params/results, create one
        if type_idx == 0 && (!inline_params.empty? || !inline_results.empty?)
          func_type = Types::FuncType.new(
            Types::ResultType.new(inline_params),
            Types::ResultType.new(inline_results)
          )
          if mod = @current_module
            type_idx = find_or_add_type(mod, func_type)
          end
        end

        AST::CallIndirectInstruction.new(type_idx, table_idx)
      when .local_get?, .local_set?, .local_tee?
        local_idx = resolve_local_index(local_names)
        AST::VarInstruction.new(opcode, local_idx)
      when .global_get?, .global_set?
        global_idx = parse_u32 # TODO: resolve global names
        AST::VarInstruction.new(opcode, global_idx)
      when .table_get?, .table_set?
        table_idx = if current_is_integer? || current_is_identifier?
                      parse_u32
                    else
                      0_u32
                    end
        AST::TableInstruction.new(opcode, table_idx)
      when .i32_load?, .i64_load?, .f32_load?, .f64_load?,
           .i32_load8_s?, .i32_load8_u?, .i32_load16_s?, .i32_load16_u?,
           .i64_load8_s?, .i64_load8_u?, .i64_load16_s?, .i64_load16_u?, .i64_load32_s?, .i64_load32_u?,
           .i32_store?, .i64_store?, .f32_store?, .f64_store?,
           .i32_store8?, .i32_store16?, .i64_store8?, .i64_store16?, .i64_store32?
        memarg = parse_memarg
        AST::MemoryInstruction.new(opcode, memarg)
      when .memory_size?, .memory_grow?
        AST::MemorySizeGrowInstruction.new(opcode)
      when .i32_const?
        value = parse_i32
        AST::I32ConstInstruction.new(value)
      when .i64_const?
        value = parse_i64
        AST::I64ConstInstruction.new(value)
      when .f32_const?
        value = parse_f32
        AST::F32ConstInstruction.new(value)
      when .f64_const?
        value = parse_f64
        AST::F64ConstInstruction.new(value)
      when .ref_null?
        ref_type = parse_value_type
        AST::RefNullInstruction.new(ref_type)
      when .ref_func?
        func_idx = parse_u32 # TODO: resolve func names
        AST::RefFuncInstruction.new(func_idx)
      else
        raise ParseError.new("Unhandled opcode: #{opcode}", current_location)
      end
    end

    private def parse_instruction_for_fc_opcode(fc_opcode : AST::FcOpcode) : AST::Instruction
      case fc_opcode
      when .i32_trunc_sat_f32_s?, .i32_trunc_sat_f32_u?,
           .i32_trunc_sat_f64_s?, .i32_trunc_sat_f64_u?,
           .i64_trunc_sat_f32_s?, .i64_trunc_sat_f32_u?,
           .i64_trunc_sat_f64_s?, .i64_trunc_sat_f64_u?
        AST::FcInstruction.new(fc_opcode)
      when .memory_init?
        data_idx = parse_u32
        mem_idx = current_is_integer? ? parse_u32 : 0_u32
        AST::MemoryInitInstruction.new(data_idx, mem_idx)
      when .data_drop?
        data_idx = parse_u32
        AST::DataDropInstruction.new(data_idx)
      when .memory_copy?
        dest_mem = current_is_integer? ? parse_u32 : 0_u32
        src_mem = current_is_integer? ? parse_u32 : 0_u32
        AST::MemoryCopyInstruction.new(dest_mem, src_mem)
      when .memory_fill?
        mem_idx = current_is_integer? ? parse_u32 : 0_u32
        AST::MemoryFillInstruction.new(mem_idx)
      when .table_init?
        elem_idx = parse_u32
        table_idx = current_is_integer? ? parse_u32 : 0_u32
        AST::TableInitInstruction.new(elem_idx, table_idx)
      when .elem_drop?
        elem_idx = parse_u32
        AST::ElemDropInstruction.new(elem_idx)
      when .table_copy?
        dest_table = current_is_integer? ? parse_u32 : 0_u32
        src_table = current_is_integer? ? parse_u32 : 0_u32
        AST::TableCopyInstruction.new(dest_table, src_table)
      when .table_grow?
        table_idx = current_is_integer? ? parse_u32 : 0_u32
        AST::TableGrowInstruction.new(table_idx)
      when .table_size?
        table_idx = current_is_integer? ? parse_u32 : 0_u32
        AST::TableSizeInstruction.new(table_idx)
      when .table_fill?
        table_idx = current_is_integer? ? parse_u32 : 0_u32
        AST::TableFillInstruction.new(table_idx)
      else
        raise ParseError.new("Unhandled FC opcode: #{fc_opcode}", current_location)
      end
    end

    private def parse_v128_value : ScriptValue
      shape = expect_keyword
      bytes = StaticArray(UInt8, 16).new(0_u8)
      nan_lanes : Array(NanPattern?)? = nil

      case shape
      when "i8x16"
        16.times { |i| bytes[i] = (parse_i32 & 0xFF).to_u8 }
      when "i16x8"
        8.times do |i|
          v = (parse_i32 & 0xFFFF).to_u16
          bytes[i * 2] = (v & 0xFF).to_u8
          bytes[i * 2 + 1] = ((v >> 8) & 0xFF).to_u8
        end
      when "i32x4"
        4.times do |i|
          v = parse_i32.unsafe_as(UInt32)
          4.times { |b| bytes[i * 4 + b] = ((v >> (b * 8)) & 0xFF).to_u8 }
        end
      when "i64x2"
        2.times do |i|
          v = parse_i64.unsafe_as(UInt64)
          8.times { |b| bytes[i * 8 + b] = ((v >> (b * 8)) & 0xFF).to_u8 }
        end
      when "f32x4"
        lanes_nan = Array(NanPattern?).new(4, nil)
        has_nan_pattern = false
        4.times do |i|
          sv = parse_f32_value
          if np = sv.nan_pattern
            lanes_nan[i] = np
            has_nan_pattern = true
          end
          v = sv.f32_bits.not_nil!
          4.times { |b| bytes[i * 4 + b] = ((v >> (b * 8)) & 0xFF).to_u8 }
        end
        nan_lanes = lanes_nan if has_nan_pattern
      when "f64x2"
        lanes_nan = Array(NanPattern?).new(2, nil)
        has_nan_pattern = false
        2.times do |i|
          sv = parse_f64_value
          if np = sv.nan_pattern
            lanes_nan[i] = np
            has_nan_pattern = true
          end
          v = sv.f64_bits.not_nil!
          8.times { |b| bytes[i * 8 + b] = ((v >> (b * 8)) & 0xFF).to_u8 }
        end
        nan_lanes = lanes_nan if has_nan_pattern
      else
        raise ParseError.new("Unknown v128.const shape: #{shape}", current_location)
      end

      ScriptValue.v128(Runtime::V128.from_bytes(bytes), shape, nan_lanes)
    end

    private def parse_v128_const_bytes : StaticArray(UInt8, 16)
      parse_v128_value.v128_value.not_nil!.to_bytes
    end

    private def simd_natural_align(op : AST::SimdOpcode) : UInt32
      case op
      when .v128_load?, .v128_store? then 4_u32
      when .v128_load8x8_s?, .v128_load8x8_u?, .v128_load16x4_s?, .v128_load16x4_u?,
           .v128_load32x2_s?, .v128_load32x2_u?, .v128_load64_splat?, .v128_load64_zero?,
           .v128_load64_lane?, .v128_store64_lane? then 3_u32
      when .v128_load32_splat?, .v128_load32_zero?, .v128_load32_lane?, .v128_store32_lane? then 2_u32
      when .v128_load16_splat?, .v128_load16_lane?, .v128_store16_lane?                     then 1_u32
      else                                                                                       0_u32
      end
    end

    private def parse_instruction_for_simd_opcode(simd_opcode : AST::SimdOpcode) : AST::Instruction
      if simd_opcode.v128_const?
        AST::SimdConstInstruction.new(parse_v128_const_bytes)
      elsif simd_opcode.i8x16_shuffle?
        lanes = StaticArray(UInt8, 16).new { parse_u32.to_u8 }
        AST::SimdShuffleInstruction.new(lanes)
      elsif simd_opcode.mem_op?
        memarg = parse_memarg(simd_natural_align(simd_opcode))
        AST::SimdMemInstruction.new(simd_opcode, memarg)
      elsif simd_opcode.mem_lane_op?
        # For load*_lane / store*_lane: optional mem_idx only if followed by offset=/align= or another integer (lane)
        mem_idx = 0_u32
        first_int : UInt32? = nil
        if current_is_integer?
          first_int = parse_u32
        end
        if first_int && !current_is_keyword? && !current_is_integer?
          # The single integer was the lane index (no mem_idx, no offset=/align=)
          memarg = AST::MemArg.new(simd_natural_align(simd_opcode), 0_u64, 0_u32)
          lane = first_int.to_u8
        else
          mem_idx = first_int || 0_u32
          memarg = parse_memarg_attrs(simd_natural_align(simd_opcode), mem_idx)
          lane = parse_u32.to_u8
        end
        AST::SimdMemLaneInstruction.new(simd_opcode, memarg, lane)
      elsif simd_opcode.lane_op?
        lane = parse_u32.to_u8
        AST::SimdLaneInstruction.new(simd_opcode, lane)
      else
        AST::SimdInstruction.new(simd_opcode)
      end
    end

    private def parse_folded_instruction_for_simd_opcode(simd_opcode : AST::SimdOpcode,
                                                         body : Array(AST::Instruction),
                                                         local_names : Hash(String, UInt32),
                                                         label_names : Array(Hash(String, UInt32)),
                                                         func_names : Hash(String, UInt32),
                                                         global_names : Hash(String, UInt32),
                                                         type_names : Hash(String, UInt32)) : Nil
      instr = parse_instruction_for_simd_opcode(simd_opcode)
      while current_is_lparen?
        parse_instructions_into(body, local_names, label_names, func_names, global_names, type_names)
      end
      body << instr
    end

    private def parse_block_instruction(opcode : AST::Opcode,
                                        local_names : Hash(String, UInt32),
                                        label_names : Array(Hash(String, UInt32)),
                                        func_names : Hash(String, UInt32)) : AST::Instruction
      label : String? = nil
      if current_is_identifier?
        label = consume_identifier
      end

      block_type = parse_block_type

      # Add label scope at front (unshift) so index 0 = innermost, depth = index
      label_scope = {} of String => UInt32
      label_scope[label] = 0_u32 if label
      label_names.unshift(label_scope)

      body = [] of AST::Instruction
      until current_is_keyword? && @current_token.value == "end"
        body << parse_instruction(local_names, label_names, func_names)
      end

      expect_keyword("end")
      # Consume optional label after end (e.g., "end $done")
      if current_is_identifier?
        consume_identifier
      end
      label_names.shift # Remove from front since we used unshift

      AST::BlockInstruction.new(opcode, block_type, body)
    end

    private def parse_if_instruction(local_names : Hash(String, UInt32),
                                     label_names : Array(Hash(String, UInt32)),
                                     func_names : Hash(String, UInt32)) : AST::Instruction
      label : String? = nil
      if current_is_identifier?
        label = consume_identifier
      end

      block_type = parse_block_type

      # Add label scope at front (unshift) so index 0 = innermost, depth = index
      label_scope = {} of String => UInt32
      label_scope[label] = 0_u32 if label
      label_names.unshift(label_scope)

      then_body = [] of AST::Instruction
      until current_is_keyword? && (@current_token.value == "else" || @current_token.value == "end")
        then_body << parse_instruction(local_names, label_names, func_names)
      end

      else_body = [] of AST::Instruction
      if current_is_keyword? && @current_token.value == "else"
        advance
        # Consume optional label after else (e.g., "else $body")
        if current_is_identifier?
          consume_identifier
        end
        until current_is_keyword? && @current_token.value == "end"
          else_body << parse_instruction(local_names, label_names, func_names)
        end
      end

      expect_keyword("end")
      # Consume optional label after end (e.g., "end $body")
      if current_is_identifier?
        consume_identifier
      end
      label_names.shift # Remove from front since we used unshift

      AST::IfInstruction.new(block_type, then_body, else_body)
    end

    private def parse_block_type(type_names : Hash(String, UInt32) = {} of String => UInt32) : AST::BlockType
      if current_is_lparen?
        peek = @lexer.peek_token
        if peek.type.keyword? && peek.value == "result"
          expect_lparen
          expect_keyword("result")
          # Parse all result types
          result_types = [] of Types::ValueType
          while !current_is_rparen?
            result_types << parse_value_type
          end
          expect_rparen
          if result_types.size == 1
            AST::BlockType.value(result_types.first)
          elsif result_types.empty?
            AST::BlockType.empty
          else
            # Multi-value results without params - create type if we have module context
            if mod = @current_module
              func_type = Types::FuncType.new(
                Types::ResultType.new([] of Types::ValueType),
                Types::ResultType.new(result_types)
              )
              type_idx = find_or_add_type(mod, func_type)
              AST::BlockType.type_idx(type_idx)
            else
              AST::BlockType.multi_value(result_types)
            end
          end
        elsif peek.type.keyword? && peek.value == "type"
          expect_lparen
          expect_keyword("type")
          type_idx = resolve_type_index(type_names)
          expect_rparen
          AST::BlockType.type_idx(type_idx)
        elsif peek.type.keyword? && peek.value == "param"
          # Multi-value block type with params - parse and create type
          param_types = [] of Types::ValueType
          result_types = [] of Types::ValueType

          # Parse all (param ...) and (result ...) annotations
          while current_is_lparen?
            peek = @lexer.peek_token
            break unless peek.type.keyword? && (peek.value == "param" || peek.value == "result")

            expect_lparen
            kw = expect_keyword
            if kw == "param"
              while !current_is_rparen?
                # Skip identifier if present (named param)
                consume_identifier if current_is_identifier?
                param_types << parse_value_type
              end
            else # result
              while !current_is_rparen?
                result_types << parse_value_type
              end
            end
            expect_rparen
          end

          # Create function type and add to module
          if mod = @current_module
            func_type = Types::FuncType.new(
              Types::ResultType.new(param_types),
              Types::ResultType.new(result_types)
            )
            type_idx = find_or_add_type(mod, func_type)
            AST::BlockType.type_idx(type_idx)
          else
            # No module context - fall back to empty (will be incorrect for params)
            AST::BlockType.empty
          end
        else
          AST::BlockType.empty
        end
      else
        AST::BlockType.empty
      end
    end

    private def skip_block_type_params : Nil
      while current_is_lparen?
        peek = @lexer.peek_token
        break unless peek.type.keyword? && (peek.value == "param" || peek.value == "result")
        skip_balanced_parens
      end
    end

    private def skip_balanced_parens : Nil
      depth = 0
      loop do
        if current_is_lparen?
          depth += 1
        elsif current_is_rparen?
          depth -= 1
          if depth <= 0
            advance if depth == 0
            break
          end
        elsif current_is_eof?
          break
        end
        advance
      end
    end

    private def parse_memarg(default_align : UInt32 = 0_u32) : AST::MemArg
      mem_idx = 0_u32
      if current_is_integer?
        mem_idx = parse_u32
      end
      parse_memarg_attrs(default_align, mem_idx)
    end

    private def parse_memarg_attrs(default_align : UInt32 = 0_u32, mem_idx : UInt32 = 0_u32) : AST::MemArg
      offset = 0_u64
      align = default_align

      loop do
        break unless current_is_keyword?

        tok = @current_token.value
        if tok.starts_with?("offset=")
          offset_str = tok[7..].gsub("_", "")
          offset = offset_str.starts_with?("0x") || offset_str.starts_with?("0X") ? offset_str[2..].to_u64(16) : offset_str.to_u64
          advance
          next
        end

        if tok.starts_with?("align=")
          align_str = tok[6..]
          align_value = parse_integer_value(align_str).to_u32

          if align_value == 0_u32 || (align_value & (align_value - 1_u32)) != 0_u32
            raise ParseError.new("Invalid memarg align=#{align_value} (must be power-of-two)", current_location)
          end

          align = Math.log2(align_value).to_u32
          advance
          next
        end

        break
      end

      AST::MemArg.new(align, offset, mem_idx)
    end

    # ============================================
    # Type parsing helpers
    # ============================================

    private def parse_table_type : Types::TableType
      limits = parse_limits
      elem_type = parse_value_type
      Types::TableType.new(limits, elem_type)
    end

    private def parse_mem_type : Types::MemType
      limits = parse_limits
      Types::MemType.new(limits)
    end

    private def parse_global_type : Types::GlobalType
      mutable = false
      value_type : Types::ValueType? = nil

      if current_is_lparen?
        expect_lparen
        expect_keyword("mut")
        value_type = parse_value_type
        expect_rparen
        mutable = true
      else
        value_type = parse_value_type
      end

      Types::GlobalType.new(value_type, mutable)
    end

    private def parse_limits : Types::Limits
      memory64 = false
      if current_is_keyword? && (@current_token.value == "i64" || @current_token.value == "i32")
        memory64 = (@current_token.value == "i64")
        advance
      end
      min = memory64 ? parse_i64.unsafe_as(UInt64) : parse_u32.to_u64
      max : UInt64? = nil
      if current_is_integer?
        max = memory64 ? parse_i64.unsafe_as(UInt64) : parse_u32.to_u64
      end
      shared = false
      if current_is_keyword? && @current_token.value == "shared"
        shared = true
        advance
      end
      Types::Limits.new(min, max, memory64: memory64, shared: shared)
    end

    private def parse_value_type : Types::ValueType
      keyword = expect_keyword
      case keyword
      when "i32"       then Types::ValueType::I32
      when "i64"       then Types::ValueType::I64
      when "f32"       then Types::ValueType::F32
      when "f64"       then Types::ValueType::F64
      when "v128"      then Types::ValueType::V128
      when "funcref"   then Types::ValueType::FuncRef
      when "externref" then Types::ValueType::ExternRef
      else                  raise ParseError.new("Unknown value type: #{keyword}", current_location)
      end
    end

    # ============================================
    # Index resolution helpers
    # ============================================

    private def resolve_type_index(type_names : Hash(String, UInt32)) : UInt32
      if current_is_identifier?
        name = consume_identifier
        type_names[name]? || raise ParseError.new("Unknown type: #{name}", current_location)
      else
        parse_u32
      end
    end

    private def resolve_func_index(func_names : Hash(String, UInt32), mod : AST::Module) : UInt32
      if current_is_identifier?
        name = consume_identifier
        func_names[name]? || raise ParseError.new("Unknown function: #{name}", current_location)
      else
        parse_u32
      end
    end

    private def resolve_table_index(table_names : Hash(String, UInt32)) : UInt32
      if current_is_identifier?
        name = consume_identifier
        table_names[name]? || raise ParseError.new("Unknown table: #{name}", current_location)
      else
        parse_u32
      end
    end

    private def resolve_memory_index(memory_names : Hash(String, UInt32)) : UInt32
      if current_is_identifier?
        name = consume_identifier
        memory_names[name]? || raise ParseError.new("Unknown memory: #{name}", current_location)
      else
        parse_u32
      end
    end

    private def resolve_local_index(local_names : Hash(String, UInt32)) : UInt32
      if current_is_identifier?
        name = consume_identifier
        local_names[name]? || raise ParseError.new("Unknown local: #{name}", current_location)
      else
        parse_u32
      end
    end

    private def resolve_label_index(label_names : Array(Hash(String, UInt32))) : UInt32
      if current_is_identifier?
        name = consume_identifier
        # label_names[0] is the innermost scope (added via unshift)
        # Depth 0 means current block, depth 1 means one level out, etc.
        # So we iterate from front (innermost) to back (outermost) and the
        # array index IS the depth.
        label_names.each_with_index do |scope, depth|
          if scope.has_key?(name)
            return depth.to_u32
          end
        end
        raise ParseError.new("Unknown label: #{name}", current_location)
      else
        parse_u32
      end
    end

    # Alias for folded instruction parsing
    private def parse_func_index(func_names : Hash(String, UInt32)) : UInt32
      if current_is_identifier?
        name = consume_identifier
        func_names[name]? || raise ParseError.new("Unknown function: #{name}", current_location)
      else
        parse_u32
      end
    end

    # Alias for folded instruction parsing
    private def parse_local_index(local_names : Hash(String, UInt32)) : UInt32
      resolve_local_index(local_names)
    end

    # Parse global index with optional name resolution
    private def parse_global_index(global_names : Hash(String, UInt32)? = nil) : UInt32
      if current_is_identifier?
        name = consume_identifier
        if gn = global_names
          gn[name]? || raise ParseError.new("Unknown global: #{name}", current_location)
        else
          raise ParseError.new("Named global references not supported in this context", current_location)
        end
      else
        parse_u32
      end
    end

    # Parse table index (simple version for folded instructions)
    private def parse_table_index : UInt32
      if current_is_identifier?
        consume_identifier
        raise ParseError.new("Named table references not yet supported in folded instructions", current_location)
      else
        parse_u32
      end
    end

    # Parse call_indirect indices (type and table)
    private def parse_call_indirect_indices : Tuple(UInt32, UInt32)
      # Parse table index if present, otherwise default to 0
      table_idx = 0_u32
      if current_is_integer?
        table_idx = parse_u32
      end
      # Expect (type ...)
      expect_lparen
      expect_keyword("type")
      type_idx = parse_u32
      expect_rparen
      {type_idx, table_idx}
    end

    private def parse_export_index(kind : Types::ExternalKind,
                                   func_names : Hash(String, UInt32),
                                   table_names : Hash(String, UInt32),
                                   memory_names : Hash(String, UInt32),
                                   global_names : Hash(String, UInt32),
                                   mod : AST::Module) : UInt32
      if current_is_identifier?
        name = consume_identifier
        case kind
        when .function? then func_names[name]? || raise ParseError.new("Unknown function: #{name}", current_location)
        when .table?    then table_names[name]? || raise ParseError.new("Unknown table: #{name}", current_location)
        when .memory?   then memory_names[name]? || raise ParseError.new("Unknown memory: #{name}", current_location)
        when .global?   then global_names[name]? || raise ParseError.new("Unknown global: #{name}", current_location)
        else                 raise ParseError.new("Unknown export kind", current_location)
        end
      else
        parse_u32
      end
    end

    # ============================================
    # Numeric parsing
    # ============================================

    private def parse_u32 : UInt32
      value = expect_integer
      parse_integer_value(value).to_u32
    end

    private def parse_i32 : Int32
      value = expect_integer
      parse_integer_value(value).to_i32!
    end

    private def parse_i64 : Int64
      value = expect_integer
      parse_integer_value(value).to_i64!
    end

    private def parse_f32 : Float32
      # Handle special keywords like nan, inf, nan:0x... as f32 literals
      if current_is_keyword?
        kw = @current_token.value
        if kw.includes?("nan") || kw.includes?("inf")
          advance
          return parse_float_keyword_f32(kw)
        end
      end
      value = expect_float_or_integer
      value = value.gsub("_", "")

      # For hex floats, use precise parsing to get correct rounding
      if value.starts_with?("0x") || value.starts_with?("-0x") || value.starts_with?("+0x") ||
         value.starts_with?("0X") || value.starts_with?("-0X") || value.starts_with?("+0X")
        return parse_hex_float_f32(value)
      end

      # Parse decimal floats directly to Float32 to avoid double-rounding through Float64
      normalized = value.ends_with?('.') ? "#{value}0" : value
      normalized = normalized.gsub(".e", ".0e").gsub(".E", ".0E")
      begin
        return normalized.to_f32(strict: false)
      rescue ArgumentError
        # Fall through to Float64 fallback for special forms
      end

      f64_value = parse_float_value(value)
      # Convert to f32, handling overflow gracefully
      if f64_value.nan?
        # Preserve NaN bit pattern as much as possible
        f64_value.to_f32
      elsif f64_value.infinite?
        f64_value.to_f32
      elsif f64_value > Float32::MAX
        Float32::INFINITY
      elsif f64_value < -Float32::MAX
        -Float32::INFINITY
      elsif f64_value.abs < Float64::MIN_POSITIVE * 1e-300
        # True underflow (extremely small)
        f64_value < 0 ? -0.0_f32 : 0.0_f32
      else
        # Normal conversion - let Crystal handle it, it should work for most values
        begin
          f64_value.to_f32
        rescue OverflowError
          # Fallback for unexpected overflow
          f64_value > 0 ? Float32::INFINITY : -Float32::INFINITY
        end
      end
    end

    # Parse hex float directly to f32 with correct IEEE 754 rounding
    private def parse_hex_float_f32(value : String) : Float32
      negative = false
      if value.starts_with?("-")
        negative = true
        value = value[1..]
      elsif value.starts_with?("+")
        value = value[1..]
      end

      raise ParseError.new("Invalid hex float", current_location) unless value.starts_with?("0x") || value.starts_with?("0X")
      value = value[2..]

      # Split into significand and exponent parts
      p_pos = value.index('p') || value.index('P')
      if p_pos
        significand_str = value[0...p_pos]
        exponent = value[(p_pos + 1)..].to_i32
      else
        significand_str = value
        exponent = 0
      end

      # Parse significand as BigInt (shifted to be an integer)
      # Track how many fractional hex digits we have
      frac_bits = 0
      if dot_pos = significand_str.index('.')
        int_part = significand_str[0...dot_pos]
        frac_part = significand_str[(dot_pos + 1)..]
        frac_bits = frac_part.size * 4 # Each hex digit = 4 bits
        # Combine into one hex string and parse as BigInt
        full_hex = int_part + frac_part
      else
        full_hex = significand_str
      end

      # Remove leading zeros to avoid issues, but handle all-zeros case
      full_hex = full_hex.lstrip('0')
      if full_hex.empty?
        return negative ? -0.0_f32 : 0.0_f32
      end

      # Parse as BigInt
      significand = BigInt.new(full_hex, 16)

      if significand == 0
        return negative ? -0.0_f32 : 0.0_f32
      end

      # Adjust exponent: we multiplied by 2^frac_bits, so subtract that
      actual_exponent = exponent - frac_bits

      # Now we have: value = significand * 2^actual_exponent
      # Find the position of the most significant bit in significand
      msb_pos = significand.bit_length - 1

      # Calculate the IEEE exponent
      # value = significand * 2^actual_exponent = 2^msb_pos * (1 + frac) * 2^actual_exponent
      #       = (1 + frac) * 2^(msb_pos + actual_exponent)
      ieee_exponent = msb_pos + actual_exponent

      # Check for overflow
      if ieee_exponent > 127
        return negative ? -Float32::INFINITY : Float32::INFINITY
      end

      # Handle subnormals and underflow
      if ieee_exponent < -126
        # Subnormal: value = mantissa * 2^(-149)
        # mantissa = significand * 2^(actual_exponent + 149)
        subnormal_shift = actual_exponent + 149

        if subnormal_shift + msb_pos < -1
          # Strictly less than 0.5 * 2^-149: complete underflow to zero
          return negative ? -0.0_f32 : 0.0_f32
        end

        # Calculate mantissa for subnormal
        if subnormal_shift >= 0
          # Shift left
          raw_mantissa = significand << subnormal_shift
        else
          # Shift right with rounding
          right_shift = -subnormal_shift
          raw_mantissa = significand >> right_shift
          # Check for rounding
          if right_shift > 0
            guard_bit = ((significand >> (right_shift - 1)) & 1) != 0
            sticky_bits = right_shift > 1 && (significand & ((BigInt.new(1) << (right_shift - 1)) - 1)) != 0
            if guard_bit && (sticky_bits || (raw_mantissa & 1) != 0)
              raw_mantissa += 1
            end
          end
        end

        # Check if rounding pushed it to normalized
        if raw_mantissa >= (BigInt.new(1) << 23)
          # Became normalized (smallest normalized)
          mantissa = 0_u32
          stored_exponent = 1_u32
        else
          mantissa = raw_mantissa.to_u32 & 0x7FFFFF_u32
          stored_exponent = 0_u32
        end
      else
        # Normalized number
        stored_exponent = (ieee_exponent + 127).to_u32

        # We need 23 bits of mantissa (excluding implicit 1)
        # The implicit 1 is at position msb_pos, so we want bits [msb_pos-1..msb_pos-23]
        if msb_pos >= 23
          # Shift right and round
          shift = msb_pos - 23
          mantissa = ((significand >> shift) & 0x7FFFFF).to_u32

          # Check for rounding
          if shift > 0
            guard_bit = ((significand >> (shift - 1)) & 1) != 0
            sticky_bits = shift > 1 && (significand & ((BigInt.new(1) << (shift - 1)) - 1)) != 0
            if guard_bit && (sticky_bits || (mantissa & 1) != 0)
              mantissa += 1
              if mantissa > 0x7FFFFF_u32
                # Overflow to next exponent
                mantissa = 0_u32
                stored_exponent += 1
                if stored_exponent > 254
                  return negative ? -Float32::INFINITY : Float32::INFINITY
                end
              end
            end
          end
        else
          # Shift left - significand has fewer bits than needed
          shift = 23 - msb_pos
          mantissa = ((significand << shift) & 0x7FFFFF).to_u32
        end
      end

      # Assemble the f32 bits
      sign_bit = negative ? 0x80000000_u32 : 0_u32
      exp_bits = (stored_exponent & 0xFF) << 23
      bits = sign_bit | exp_bits | mantissa

      bits.unsafe_as(Float32)
    end

    private def parse_f64 : Float64
      # Handle special keywords like nan, inf, nan:0x... as f64 literals
      if current_is_keyword?
        kw = @current_token.value
        if kw.includes?("nan") || kw.includes?("inf")
          advance
          return parse_float_keyword_f64(kw)
        end
      end
      value = expect_float_or_integer
      parse_float_value(value).to_f64
    end

    private def parse_float_keyword_f32(kw : String) : Float32
      case kw
      when "nan", "+nan"
        Float32::NAN
      when "-nan"
        (-Float32::NAN)
      when "inf", "+inf"
        Float32::INFINITY
      when "-inf"
        -Float32::INFINITY
      else
        # Handle nan:0xNNNNNN (NaN with payload)
        if kw.includes?(":0x") && kw.includes?("nan")
          bits = parse_nan_payload_f32(kw)
          bits.unsafe_as(Float32)
        else
          raise ParseError.new("Unknown float keyword: #{kw}", current_location)
        end
      end
    end

    private def parse_float_keyword_f64(kw : String) : Float64
      case kw
      when "nan", "+nan"
        Float64::NAN
      when "-nan"
        (-Float64::NAN)
      when "inf", "+inf"
        Float64::INFINITY
      when "-inf"
        -Float64::INFINITY
      else
        # Handle nan:0xNNNNNN (NaN with payload)
        if kw.includes?(":0x") && kw.includes?("nan")
          bits = parse_nan_payload_f64(kw)
          bits.unsafe_as(Float64)
        else
          raise ParseError.new("Unknown float keyword: #{kw}", current_location)
        end
      end
    end

    private def parse_integer_value(value : String) : Int64
      value = value.gsub("_", "")

      if value.starts_with?("0x") || value.starts_with?("0X")
        # Positive hex - parse as unsigned then reinterpret as signed
        hex_part = value[2..]
        hex_part.to_u64(16).to_i64!
      elsif value.starts_with?("-0x") || value.starts_with?("-0X")
        # Negative hex - need to handle Int64::MIN specially
        hex_part = value[3..]
        abs_value = hex_part.to_u64(16)
        if abs_value == 0x8000000000000000_u64
          # This is Int64::MIN
          Int64::MIN
        else
          -abs_value.to_i64!
        end
      elsif value.starts_with?("+0x") || value.starts_with?("+0X")
        # Positive hex with sign
        hex_part = value[3..]
        hex_part.to_u64(16).to_i64!
      elsif value.starts_with?("-")
        # Negative decimal - need to handle Int64::MIN specially
        # because its absolute value (2^63) doesn't fit in Int64
        abs_part = value[1..]
        abs_value = abs_part.to_u64
        if abs_value == 0x8000000000000000_u64
          # This is Int64::MIN
          Int64::MIN
        else
          -abs_value.to_i64!
        end
      elsif value.starts_with?("+")
        # Positive decimal with sign - may be unsigned reinterpreted as signed
        unsigned_part = value[1..]
        begin
          unsigned_part.to_i64
        rescue ArgumentError
          # Value too large for signed i64, parse as unsigned and reinterpret
          unsigned_part.to_u64.to_i64!
        end
      else
        # Positive decimal without sign - may be unsigned reinterpreted as signed
        begin
          value.to_i64
        rescue ArgumentError
          # Value too large for signed i64 (e.g. 18446744073709551615 = -1)
          # Parse as unsigned and reinterpret bits as signed
          value.to_u64.to_i64!
        end
      end
    end

    private def parse_float_value(value : String) : Float64
      value = value.gsub("_", "")

      case value
      when "nan", "+nan"
        Float64::NAN
      when "-nan"
        -Float64::NAN # Negative NaN (sign bit set)
      when "inf", "+inf"
        Float64::INFINITY
      when "-inf"
        -Float64::INFINITY
      else
        if value.starts_with?("0x") || value.starts_with?("-0x") || value.starts_with?("+0x") ||
           value.starts_with?("0X") || value.starts_with?("-0X") || value.starts_with?("+0X")
          parse_hex_float(value)
        elsif value.includes?('.') || value.includes?('e') || value.includes?('E')
          value.to_f64
        else
          # Handle large integers that might overflow Int64
          parse_int_as_float(value)
        end
      end
    end

    # Parse an integer string to Float64, handling values too large for Int64
    private def parse_int_as_float(value : String) : Float64
      negative = false
      if value.starts_with?("-")
        negative = true
        value = value[1..]
      elsif value.starts_with?("+")
        value = value[1..]
      end

      # Use BigInt for accurate parsing of large integers
      big = BigInt.new(value)
      result = big_int_to_f64(big)
      negative ? -result : result
    end

    # Convert BigInt to Float64 with correct rounding
    private def big_int_to_f64(value : BigInt) : Float64
      return 0.0 if value == 0

      # Get the bit length to determine the IEEE exponent
      bit_length = value.bit_length
      ieee_exponent = bit_length - 1

      # Check for overflow
      if ieee_exponent > 1023
        return Float64::INFINITY
      end

      # f64 has 52 mantissa bits + 1 implicit bit = 53 total precision bits
      if bit_length <= 53
        # Value fits exactly in f64 mantissa
        return value.to_f64
      end

      # Need to round - shift right and apply rounding
      shift = bit_length - 53
      mantissa = (value >> shift).to_u64

      # Check for rounding using guard, round, and sticky bits
      guard_bit = ((value >> (shift - 1)) & 1) != 0
      sticky_bits = shift > 1 && (value & ((BigInt.new(1) << (shift - 1)) - 1)) != 0

      # Round to nearest, ties to even
      if guard_bit && (sticky_bits || (mantissa & 1) != 0)
        mantissa += 1
        if mantissa >= (1_u64 << 53)
          # Overflow to next exponent
          mantissa >>= 1
          ieee_exponent += 1
          if ieee_exponent > 1023
            return Float64::INFINITY
          end
        end
      end

      # Assemble the f64 bits
      # Remove the implicit 1 from mantissa
      mantissa_bits = mantissa & ((1_u64 << 52) - 1)
      exp_bits = ((ieee_exponent + 1023).to_u64 & 0x7FF) << 52
      bits = exp_bits | mantissa_bits

      bits.unsafe_as(Float64)
    end

    private def parse_hex_float(value : String) : Float64
      negative = false
      if value.starts_with?("-")
        negative = true
        value = value[1..]
      elsif value.starts_with?("+")
        value = value[1..]
      end

      raise ParseError.new("Invalid hex float: missing 0x prefix", current_location) unless value.starts_with?("0x") || value.starts_with?("0X")
      value = value[2..]

      p_pos = value.index('p') || value.index('P')
      if p_pos
        significand_str = value[0...p_pos]
        exponent = value[(p_pos + 1)..].to_i64
      else
        significand_str = value
        exponent = 0_i64
      end

      frac_bits = 0_i64
      if dot_pos = significand_str.index('.')
        int_part = significand_str[0...dot_pos]
        frac_part = significand_str[(dot_pos + 1)..]
        frac_bits = frac_part.size.to_i64 * 4_i64
        full_hex = int_part + frac_part
      else
        full_hex = significand_str
      end

      full_hex = full_hex.lstrip('0')
      if full_hex.empty?
        return negative ? -0.0_f64 : 0.0_f64
      end

      significand = BigInt.new(full_hex, 16)
      return negative ? -0.0_f64 : 0.0_f64 if significand == 0

      actual_exponent = exponent - frac_bits
      msb_pos = (significand.bit_length - 1).to_i64
      ieee_exponent = msb_pos + actual_exponent

      if ieee_exponent > 1023
        return negative ? -Float64::INFINITY : Float64::INFINITY
      end

      if ieee_exponent < -1022
        subnormal_shift = actual_exponent + 1074
        if subnormal_shift + msb_pos < -1
          return negative ? -0.0_f64 : 0.0_f64
        end

        if subnormal_shift >= 0
          raw_mantissa = significand << subnormal_shift.to_i32
        else
          right_shift = (-subnormal_shift).to_i32
          raw_mantissa = significand >> right_shift
          if right_shift > 0
            guard_bit = ((significand >> (right_shift - 1)) & 1) != 0
            sticky_bits = right_shift > 1 && (significand & ((BigInt.new(1) << (right_shift - 1)) - 1)) != 0
            if guard_bit && (sticky_bits || (raw_mantissa & 1) != 0)
              raw_mantissa += 1
            end
          end
        end

        if raw_mantissa >= (BigInt.new(1) << 52)
          mantissa = 0_u64
          stored_exponent = 1_u64
        else
          mantissa = raw_mantissa.to_u64 & 0x000F_FFFF_FFFF_FFFF_u64
          stored_exponent = 0_u64
        end
      else
        stored_exponent = (ieee_exponent + 1023).to_u64
        if msb_pos >= 52
          shift = (msb_pos - 52).to_i32
          mantissa = ((significand >> shift) & 0x000F_FFFF_FFFF_FFFF_u64).to_u64
          if shift > 0
            guard_bit = ((significand >> (shift - 1)) & 1) != 0
            sticky_bits = shift > 1 && (significand & ((BigInt.new(1) << (shift - 1)) - 1)) != 0
            if guard_bit && (sticky_bits || (mantissa & 1) != 0)
              mantissa += 1
              if mantissa > 0x000F_FFFF_FFFF_FFFF_u64
                mantissa = 0_u64
                stored_exponent += 1
                if stored_exponent >= 2047
                  return negative ? -Float64::INFINITY : Float64::INFINITY
                end
              end
            end
          end
        else
          shift = (52 - msb_pos).to_i32
          mantissa = ((significand << shift) & 0x000F_FFFF_FFFF_FFFF_u64).to_u64
        end
      end

      sign_bit = negative ? (1_u64 << 63) : 0_u64
      bits = sign_bit | (stored_exponent << 52) | mantissa
      bits.unsafe_as(Float64)
    end

    # Parse a hex integer string to Float64, handling values too large for Int64
    private def parse_hex_int_as_float(value : String) : Float64
      return 0.0 if value.empty?

      # Try parsing as Int64 first (faster and more accurate for small values)
      begin
        return value.to_i64(16).to_f64
      rescue ArgumentError
        # Value too large for Int64, parse digit by digit into Float64
        result = 0.0
        value.each_char do |c|
          result = result * 16.0 + c.to_i(16).to_f64
        end
        return result
      end
    end

    # ============================================
    # Helper methods
    # ============================================

    private def find_or_add_type(mod : AST::Module, func_type : Types::FuncType) : UInt32
      mod.types.each_with_index do |existing_type, idx|
        if existing_type == func_type
          return idx.to_u32
        end
      end

      mod.types << func_type
      (mod.types.size - 1).to_u32
    end

    private def count_imported_functions(mod : AST::Module) : Int32
      mod.imports.count(&.kind.function?)
    end

    private def count_imported_globals(mod : AST::Module) : Int32
      mod.imports.count(&.kind.global?)
    end

    private def decode_binary_string(str : String) : Bytes
      # The lexer unescapes \XX to characters, but for binary strings we need
      # raw byte values. Characters > 127 get UTF-8 encoded when we call .to_slice,
      # which is incorrect. Instead, we need to extract the codepoint values directly.
      bytes = Bytes.new(str.size)
      str.each_char_with_index do |ch, i|
        # Each character's codepoint should be 0-255 for binary data
        codepoint = ch.ord
        if codepoint > 255
          raise ParseError.new("Invalid byte value in binary string: #{codepoint}", current_location)
        end
        bytes[i] = codepoint.to_u8
      end
      bytes
    end

    # ============================================
    # Token helpers
    # ============================================

    private def current_location : SourceLocation
      loc = @current_token.location
      SourceLocation.new(@filename, loc.line, loc.column)
    end

    private def advance : Nil
      @current_token = @lexer.next_token
    end

    private def current_is_lparen? : Bool
      @current_token.type.l_paren?
    end

    private def current_is_rparen? : Bool
      @current_token.type.r_paren?
    end

    private def current_is_keyword? : Bool
      @current_token.type.keyword?
    end

    private def current_is_identifier? : Bool
      @current_token.type.identifier?
    end

    private def current_is_integer? : Bool
      @current_token.type.integer?
    end

    private def current_is_string? : Bool
      @current_token.type.string?
    end

    private def current_is_eof? : Bool
      @current_token.type.eof?
    end

    private def peek_keyword : String?
      return nil unless current_is_keyword?
      @current_token.value
    end

    private def expect_lparen : Nil
      raise ParseError.new("Expected '('", current_location) unless current_is_lparen?
      advance
    end

    private def expect_rparen : Nil
      raise ParseError.new("Expected ')'", current_location) unless current_is_rparen?
      advance
    end

    private def expect_keyword : String
      raise ParseError.new("Expected keyword", current_location) unless current_is_keyword?
      value = @current_token.value
      advance
      value
    end

    private def expect_keyword(expected : String) : Nil
      keyword = expect_keyword
      raise ParseError.new("Expected '#{expected}', got '#{keyword}'", current_location) unless keyword == expected
    end

    private def expect_integer : String
      raise ParseError.new("Expected integer", current_location) unless current_is_integer?
      value = @current_token.value
      advance
      value
    end

    private def expect_float_or_integer : String
      unless @current_token.type.float? || @current_token.type.integer?
        raise ParseError.new("Expected float or integer", current_location)
      end
      value = @current_token.value
      advance
      value
    end

    private def expect_string : String
      raise ParseError.new("Expected string", current_location) unless current_is_string?
      value = @current_token.value
      advance
      value
    end

    private def consume_keyword : String
      value = @current_token.value
      advance
      value
    end

    private def consume_identifier : String
      value = @current_token.value
      advance
      value
    end
  end

  # Exception raised when `Parser` encounters invalid or unexpected WAST syntax.
  #
  # ```
  # begin
  #   Awsm::Script::Parser.parse("(unknown_cmd)")
  # rescue ex : Awsm::Script::ParseError
  #   puts "#{ex.location}: #{ex.message}"
  # end
  # ```
  class ParseError < Exception
    getter location : SourceLocation

    # Creates a new `ParseError` with an error `message` and source `location`.
    #
    # - `message`: Human-readable description of the syntax error.
    # - `location`: The `SourceLocation` where the error occurred.
    def initialize(message : String, @location : SourceLocation)
      super("#{message} at #{location}")
    end
  end
end
