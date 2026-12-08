# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Skir
  # Immutable case-insensitive, multi-value HTTP/RPC headers container.
  #
  # Supports read-only lookup and enumeration (`headers["authorization"]`,
  # `headers.get("authorization")`, `headers.key?("x-key")`, `headers.each`,
  # `headers.get_list("x-tag")`, `headers.multi_items`), static factory helpers
  # (`Headers.empty`, `Headers.of(...)`, `Headers.builder`), non-mutating
  # copy helpers (`with_set`, `with_appended`, `without`, `overridden_with`,
  # `merged_with`), and incremental construction via {Headers::Builder}.
  class Headers
    extend T::Sig
    extend T::Generic
    include Enumerable

    Elem = type_member { { fixed: [String, String] } }

    # Mutable builder for constructing an immutable {Headers} instance (also used
    # for staging outgoing response headers and trailers on `ServerCallContext`).
    class Builder
      extend T::Sig

      sig { params(init: T.nilable(T.any(Headers, Builder, T::Hash[T.untyped, T.untyped], T::Array[T.untyped]))).void }
      def initialize(init = nil)
        @entries = T.let({}, T::Hash[String, T::Array[String]])
        populate(init)
      end

      # Replaces any existing values for `key` with `value` (or an array of values).
      sig { params(key: T.any(String, Symbol), value: T.any(String, T::Array[String])).returns(Builder) }
      def set(key, value)
        k = key.to_s.strip.downcase
        return self if k.empty?

        if value.is_a?(Array)
          cleaned = value.map(&:to_s)
          if cleaned.empty?
            @entries.delete(k)
          else
            @entries[k] = cleaned
          end
        else
          @entries[k] = [value.to_s]
        end
        self
      end

      sig { params(key: T.any(String, Symbol), value: T.any(String, T::Array[String])).returns(T.any(String, T::Array[String])) }
      def []=(key, value)
        set(key, value)
        value
      end

      # Appends an additional value for `key`.
      sig { params(key: T.any(String, Symbol), value: String).returns(Builder) }
      def append(key, value)
        k = key.to_s.strip.downcase
        return self if k.empty?

        bucket = @entries[k]
        if bucket.nil?
          @entries[k] = [value.to_s]
        else
          bucket << value.to_s
        end
        self
      end

      alias add append

      # Removes all values for `key` if present (no-op if absent).
      sig { params(key: T.any(String, Symbol)).returns(Builder) }
      def delete(key)
        @entries.delete(key.to_s.strip.downcase)
        self
      end

      # Removes all staged headers.
      sig { returns(Builder) }
      def clear
        @entries.clear
        self
      end

      # Returns all values for `key` joined with `", "`, or `nil` if absent.
      sig { params(key: T.any(String, Symbol)).returns(T.nilable(String)) }
      def get(key)
        vals = @entries[key.to_s.strip.downcase]
        return nil if vals.nil? || vals.empty?

        vals.join(", ")
      end

      alias [] get

      # Returns the first value for `key`, or `nil` if absent.
      sig { params(key: T.any(String, Symbol)).returns(T.nilable(String)) }
      def get_first(key)
        vals = @entries[key.to_s.strip.downcase]
        vals && !vals.empty? ? vals[0] : nil
      end

      # Returns a fresh array of all individual values stored for `key` (`[]` if absent).
      sig { params(key: T.any(String, Symbol)).returns(T::Array[String]) }
      def get_list(key)
        vals = @entries[key.to_s.strip.downcase]
        vals ? vals.dup : []
      end

      alias get_all get_list

      # Returns `true` if `key` is present (case-insensitive).
      sig { params(key: T.any(String, Symbol)).returns(T::Boolean) }
      def has?(key)
        @entries.key?(key.to_s.strip.downcase)
      end

      alias key? has?

      sig { returns(T::Boolean) }
      def empty?
        @entries.empty?
      end

      sig { returns(Integer) }
      def size
        @entries.size
      end

      alias length size

      sig { returns(T::Array[String]) }
      def keys
        @entries.keys
      end

      sig { returns(T::Array[[String, String]]) }
      def multi_items
        out = T.let([], T::Array[[String, String]])
        @entries.each do |k, vals|
          vals.each { |v| out << [k, v] }
        end
        out
      end

      sig { returns(T::Hash[String, T::Array[String]]) }
      def to_multi_hash
        out = T.let({}, T::Hash[String, T::Array[String]])
        @entries.each { |k, vals| out[k] = vals.dup }
        out
      end

      # Builds an immutable {Headers} snapshot of the staged entries.
      sig { returns(Headers) }
      def build
        return Headers.empty if @entries.empty?

        Headers.new(self)
      end

      private

      sig { params(init: T.nilable(T.any(Headers, Builder, T::Hash[T.untyped, T.untyped], T::Array[T.untyped]))).void }
      def populate(init)
        return if init.nil?

        if init.is_a?(Headers)
          init.to_multi_hash.each do |k, vals|
            @entries[k] = vals.dup unless vals.empty?
          end
        elsif init.is_a?(Builder)
          init.to_multi_hash.each do |k, vals|
            @entries[k] = vals.dup unless vals.empty?
          end
        elsif init.is_a?(Hash)
          init.each do |raw_key, raw_val|
            next if raw_val.nil?

            key_str = raw_key.to_s
            if raw_val.is_a?(Array)
              raw_val.each do |item|
                append(key_str, item.to_s) unless item.nil?
              end
            else
              set(key_str, raw_val.to_s)
            end
          end
        else
          init.each do |pair|
            next unless pair.is_a?(Array) && pair.length >= 2

            raw_key = pair[0]
            raw_val = pair[1]
            append(raw_key.to_s, raw_val.to_s) unless raw_key.nil? || raw_val.nil?
          end
        end
      end
    end

    # Accepted initializer forms for {Headers}.
    Init = T.type_alias do
      T.nilable(
        T.any(
          Headers,
          Builder,
          T::Hash[T.untyped, T.untyped],
          T::Array[T.untyped]
        )
      )
    end

    # Initializes an immutable {Headers} instance from another {Headers}, a
    # {Builder}, a `Hash` (mapping string/symbol keys to strings, arrays of
    # strings, or `nil`), an `Array` of `[key, value]` pairs, or `nil`.
    sig { params(init: Init).void }
    def initialize(init = nil)
      raw = T.let({}, T::Hash[String, T::Array[String]])
      unless init.nil?
        source =
          if init.is_a?(Headers) || init.is_a?(Builder)
            init.to_multi_hash
          else
            Builder.new(init).to_multi_hash
          end
        source.each do |k, vals|
          next if vals.empty?

          raw[k.dup.freeze] = vals.map { |v| v.dup.freeze }.freeze
        end
      end
      @entries = T.let(raw.freeze, T::Hash[String, T::Array[String]])
      freeze
    end

    EMPTY = T.let(Headers.new, Headers)

    # Returns the shared empty immutable {Headers} singleton.
    sig { returns(Headers) }
    def self.empty
      EMPTY
    end

    # Constructs an immutable {Headers} instance from any accepted {Init} value.
    sig { params(init: Init).returns(Headers) }
    def self.of(init = nil)
      return EMPTY if init.nil?
      return init if init.is_a?(Headers)

      Headers.new(init)
    end

    # Creates a new mutable {Headers::Builder}, optionally seeded with `init`.
    sig { params(init: Init).returns(Builder) }
    def self.builder(init = nil)
      Builder.new(init)
    end

    # Returns all values for `key` joined with `", "`, or `nil` if `key` is absent.
    sig { params(key: T.any(String, Symbol)).returns(T.nilable(String)) }
    def get(key)
      vals = @entries[key.to_s.strip.downcase]
      return nil if vals.nil? || vals.empty?

      vals.join(", ")
    end

    alias [] get

    # Returns the first value stored for `key`, or `nil` if absent.
    sig { params(key: T.any(String, Symbol)).returns(T.nilable(String)) }
    def get_first(key)
      vals = @entries[key.to_s.strip.downcase]
      vals && !vals.empty? ? vals[0] : nil
    end

    # Returns a fresh array of all individual values stored for `key` (`[]` if absent).
    sig { params(key: T.any(String, Symbol)).returns(T::Array[String]) }
    def get_list(key)
      vals = @entries[key.to_s.strip.downcase]
      vals ? vals.dup : []
    end

    alias get_all get_list

    # Returns `true` if `key` is present (case-insensitive).
    sig { params(key: T.any(String, Symbol)).returns(T::Boolean) }
    def has?(key)
      @entries.key?(key.to_s.strip.downcase)
    end

    alias key? has?

    # Returns `true` if `key` is present (case-insensitive).
    sig { params(key: T.untyped).returns(T::Boolean) }
    def include?(key)
      return false unless key.is_a?(String) || key.is_a?(Symbol)

      @entries.key?(key.to_s.strip.downcase)
    end

    # Returns `true` when no headers are stored.
    sig { returns(T::Boolean) }
    def empty?
      @entries.empty?
    end

    # Number of distinct lowercase header keys stored.
    sig { returns(Integer) }
    def size
      @entries.size
    end

    alias length size

    # Yields `[lowercase_key, comma_joined_value]` for every distinct header key.
    sig do
      override
        .params(blk: T.nilable(T.proc.params(arg0: [String, String]).void))
        .returns(T.untyped)
    end
    def each(&blk)
      return enum_for(:each) if blk.nil?

      @entries.each do |k, vals|
        blk.call([k, vals.join(", ")]) unless vals.empty?
      end
      self
    end

    alias each_pair each

    # Returns all distinct lowercase header keys.
    sig { returns(T::Array[String]) }
    def keys
      @entries.keys
    end

    # Returns comma-joined values for each distinct header key.
    sig { returns(T::Array[String]) }
    def values
      @entries.values.map { |vals| vals.join(", ") }
    end

    # Returns a `{ lowercase_key => comma_joined_value }` `Hash`.
    sig { returns(T::Hash[String, String]) }
    def to_h
      out = T.let({}, T::Hash[String, String])
      @entries.each do |k, vals|
        out[k] = vals.join(", ") unless vals.empty?
      end
      out
    end

    # Returns all `[lowercase_key, individual_value]` pairs preserving duplicates.
    sig { returns(T::Array[[String, String]]) }
    def multi_items
      out = T.let([], T::Array[[String, String]])
      @entries.each do |k, vals|
        vals.each do |v|
          out << [k, v]
        end
      end
      out
    end

    # Returns a deep copy of the `{ lowercase_key => [values...] }` hash.
    sig { returns(T::Hash[String, T::Array[String]]) }
    def to_multi_hash
      out = T.let({}, T::Hash[String, T::Array[String]])
      @entries.each do |k, vals|
        out[k] = vals.dup
      end
      out
    end

    # Returns a mutable {Builder} pre-populated with all entries from `self`.
    sig { returns(Builder) }
    def to_builder
      Builder.new(self)
    end

    # Returns `self` (since {Headers} is immutable).
    sig { returns(Headers) }
    def copy
      self
    end

    # Returns a new {Headers} with `key` replaced by `value` (or array of values).
    sig { params(key: T.any(String, Symbol), value: T.any(String, T::Array[String])).returns(Headers) }
    def with_set(key, value)
      to_builder.set(key, value).build
    end

    # Returns a new {Headers} with `value` appended to `key`.
    sig { params(key: T.any(String, Symbol), value: String).returns(Headers) }
    def with_appended(key, value)
      to_builder.append(key, value).build
    end

    # Returns a new {Headers} with all values for `key` removed.
    sig { params(key: T.any(String, Symbol)).returns(Headers) }
    def without(key)
      return self unless has?(key)

      to_builder.delete(key).build
    end

    # Returns a new {Headers} starting from `self` where any key present in
    # `extra` replaces matching keys from `self` (preserving multi-values within `extra`).
    sig { params(extra: Init).returns(Headers) }
    def overridden_with(extra)
      return self if extra.nil?

      parsed = extra.is_a?(Headers) ? extra : Headers.new(extra)
      return self if parsed.empty?
      return parsed if empty?

      b = to_builder
      parsed.keys.each { |k| b.delete(k) }
      parsed.multi_items.each { |k, v| b.append(k, v) }
      b.build
    end

    # Returns a new {Headers} containing `self` with all entries from `extra` appended.
    sig { params(extra: Init).returns(Headers) }
    def merged_with(extra)
      return self if extra.nil?

      parsed = extra.is_a?(Headers) ? extra : Headers.new(extra)
      return self if parsed.empty?
      return parsed if empty?

      b = to_builder
      parsed.multi_items.each { |k, v| b.append(k, v) }
      b.build
    end

    sig { params(other: BasicObject).returns(T::Boolean) }
    def ==(other)
      case other
      when Headers
        @entries == other.to_multi_hash
      when Hash
        self == Headers.new(other)
      else
        false
      end
    end

    alias eql? ==

    sig { returns(Integer) }
    def hash
      [Headers, @entries].hash
    end

    sig { returns(String) }
    def inspect
      "Skir::Headers(#{to_h.inspect})"
    end
  end

  # Accepted initializer forms for HTTP/RPC {Headers}.
  HeadersInit = T.type_alias { Headers::Init }
end
