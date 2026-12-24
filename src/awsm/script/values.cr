module Awsm::Script
  # A number or vector.
  record Numeric, value : Runtime::Value do
    # Whether *actual* has the same type and bits.
    def matches?(actual : Runtime::Value) : Bool
      # Crystal considers integers of different types equal.
      value.kind == actual.kind && Numeric.bits(value) == Numeric.bits(actual)
    end

    # :nodoc:
    def self.bits(value : Runtime::Value) : UInt32 | UInt64 | Runtime::V128 | Nil
      if value.kind.i32?
        value.as_i32.unsafe_as(UInt32)
      elsif value.kind.i64?
        value.as_i64.unsafe_as(UInt64)
      elsif value.kind.f32?
        value.as_f32.unsafe_as(UInt32)
      elsif value.kind.f64?
        value.as_f64.unsafe_as(UInt64)
      elsif value.kind.v128?
        value.as_v128
      end
    end
  end

  # A null reference, as in `(ref.null func)`. Without a *heap_type* it stands
  # for a null of any type.
  record NullReference, heap_type : Types::HeapType?

  # A reference made up by the script's host, identified by a number. It is
  # an `externref` if *external*, and otherwise an `anyref`.
  record HostReference, number : UInt32, external : Bool

  # Something a script passes to a function.
  alias Argument = Numeric | NullReference | HostReference

  # The sets of NaNs a result may have to belong to.
  enum NanKind
    # Only the top bit of the payload is set.
    Canonical
    # At least the top bit of the payload is set.
    Arithmetic
  end

  # A float, or vector of floats, in which some lanes may be any NaN of a kind.
  # Scalars have one lane. The other lanes are given by their bits.
  record FloatPattern, type : Types::ValueType, lane_size : Int32, lanes : Array(UInt64 | NanKind) do
    # Whether *actual* has the same type and every lane matches.
    def matches?(actual : Runtime::Value) : Bool
      lanes.each_with_index.all? do |lane, index|
        bits = lane_bits(actual, index)
        bits ? matches?(lane, bits) : false
      end
    end

    private def lane_bits(value : Runtime::Value, index : Int32) : UInt64?
      if type.f32?
        value.as_f32.unsafe_as(UInt32).to_u64 if value.kind.f32?
      elsif type.f64?
        value.as_f64.unsafe_as(UInt64) if value.kind.f64?
      elsif value.kind.v128?
        lane_size == 32 ? value.as_v128.u32(index).to_u64 : value.as_v128.u64(index)
      end
    end

    private def matches?(lane : UInt64 | NanKind, bits : UInt64) : Bool
      return bits == lane if lane.is_a?(UInt64)
      # All exponent bits and the top bit of the payload.
      quiet = lane_size == 32 ? 0x7fc0_0000_u64 : 0x7ff8_0000_0000_0000_u64
      magnitude = bits & (UInt64::MAX >> (65 - lane_size))
      lane.canonical? ? magnitude == quiet : magnitude & quiet == quiet
    end
  end

  # Any reference to something of type *type* that is not null.
  record ReferencePattern, type : Types::AbstractHeapType

  # Any of several results, where the specification leaves a choice.
  record Either, alternatives : Array(Expectation)

  # What a script accepts as a result. How references compare is up to the
  # runtime, the others have a `matches?` method.
  alias Expectation = Numeric | NullReference | HostReference | FloatPattern | ReferencePattern | Either
end
