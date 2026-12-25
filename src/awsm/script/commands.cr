module Awsm::Script
  # A parsed script.
  class Script
    getter commands : Array(Command)
    # The name the script was parsed with, if any.
    getter filename : String?

    def initialize(@commands : Array(Command), @filename : String? = nil)
    end
  end

  # Calls the exported function *name* of the instance called *instance*, or
  # of the latest one.
  record Invoke, instance : String?, name : String, arguments : Array(Argument)

  # Reads the exported global *name*.
  record Get, instance : String?, name : String

  # Something that is done with an instance.
  alias Action = Invoke | Get

  # A module given in the binary format.
  record BinaryModule, bytes : Bytes

  # A module given as a string of text, which may be malformed.
  record QuotedModule, text : String

  # A step of a script.
  abstract class Command
    # Where the command starts.
    getter location : Text::Location

    def initialize(@location : Text::Location)
    end

    # The keyword of the command, for example `assert_return`.
    abstract def type : String
  end

  # Introduces an instance or module that later commands can refer to.
  abstract class DefinitionCommand < Command
    # The name given to it, without the `$`.
    getter name : String?

    def initialize(location : Text::Location, @name : String?)
      super(location)
    end
  end

  # Defines a module and, unless it is a *definition* only, instantiates it.
  class ModuleCommand < DefinitionCommand
    getter source : AST::Module | BinaryModule | QuotedModule
    getter? definition : Bool

    def initialize(location : Text::Location, name : String?, @source : AST::Module | BinaryModule | QuotedModule,
                   @definition : Bool = false)
      super(location, name)
    end

    def type : String
      definition? ? "module_definition" : "module"
    end

    # The module, if it is given as plain text.
    def ast_module : AST::Module?
      @source.as?(AST::Module)
    end

    # The module, after parsing it if necessary. Raises `Error::ParseError` if
    # it is malformed.
    def decode : AST::Module
      case source = @source
      in AST::Module  then source
      in BinaryModule then Binary::Parser.parse(source.bytes)
      in QuotedModule then Text::Parser.parse(source.text)
      end
    end
  end

  # Instantiates the module called *definition*, or the latest one.
  class InstanceCommand < DefinitionCommand
    getter definition : String?

    def initialize(location : Text::Location, name : String?, @definition : String?)
      super(location, name)
    end

    def type : String
      "module_instance"
    end
  end

  # Makes the exports of an instance importable from the module *namespace*.
  class RegisterCommand < Command
    getter namespace : String
    # Name of the instance, or `nil` for the latest one.
    getter instance : String?

    def initialize(location : Text::Location, @namespace : String, @instance : String?)
      super(location)
    end

    def type : String
      "register"
    end
  end

  # Performs an action and ignores its results.
  class ActionCommand < Command
    getter action : Action

    def initialize(location : Text::Location, @action : Action)
      super(location)
    end

    def type : String
      "action"
    end
  end

  # Expects an action to have certain results.
  class AssertReturnCommand < ActionCommand
    getter expected : Array(Expectation)

    def initialize(location : Text::Location, action : Action, @expected : Array(Expectation))
      super(location, action)
    end

    def type : String
      "assert_return"
    end
  end

  # Expects an action to fail.
  class AssertFailureCommand < ActionCommand
    # The ways an action can fail.
    enum Kind
      Trap
      # The call stack runs out.
      Exhaustion
      # An exception is not caught.
      Exception
    end

    getter kind : Kind
    # The reference interpreter's error message. Empty for exceptions.
    getter message : String

    def initialize(location : Text::Location, action : Action, @kind : Kind, @message : String)
      super(location, action)
    end

    def type : String
      "assert_#{@kind.to_s.downcase}"
    end
  end

  # Expects a module to be unusable.
  class AssertModuleCommand < Command
    # The stages at which a module can fail.
    enum Kind
      Malformed
      Invalid
      # A custom section is malformed.
      MalformedCustom
      # A custom section is invalid.
      InvalidCustom
      # Its imports do not fit.
      Unlinkable
      # Instantiation traps.
      Uninstantiable
    end

    getter kind : Kind
    getter target : DefinitionCommand
    # The reference interpreter's error message.
    getter message : String

    def initialize(location : Text::Location, @kind : Kind, @target : DefinitionCommand, @message : String)
      super(location)
    end

    def type : String
      "assert_#{@kind.to_s.underscore}"
    end
  end

  # Runs commands at the same time as the ones that follow. Names and
  # registrations are the thread's own.
  class ThreadCommand < Command
    # What `WaitCommand` calls the thread, without the `$`.
    getter name : String
    # Name of the only instance of the script that the thread can refer to.
    getter shared : String?
    # What the thread does.
    getter commands : Array(Command)

    def initialize(location : Text::Location, @name : String, @shared : String?, @commands : Array(Command))
      super(location)
    end

    def type : String
      "thread"
    end
  end

  # Waits until a thread is finished.
  class WaitCommand < Command
    # Name of the thread.
    getter thread : String

    def initialize(location : Text::Location, @thread : String)
      super(location)
    end

    def type : String
      "wait"
    end
  end
end
