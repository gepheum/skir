# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require_relative "binary"
require_relative "type_adapter"

module Skir
  module Internal
    module DepthUtils
      extend T::Sig

      # Rejects JSON whose container nesting exceeds max_nesting_depth, without recursive parsing.
      # Scalars have depth 0; arrays and objects add one level, even when empty.
      # This is a depth check, not a full JSON validator.
      sig { params(json_code: String, max_nesting_depth: Integer).void }
      def self.expect_json_depth_within_limit(json_code, max_nesting_depth)
        raise ArgumentError, "max_nesting_depth must be non-negative" if max_nesting_depth < 0

        depth = 0
        in_string = T.let(false, T::Boolean)
        escaped = T.let(false, T::Boolean)

        json_code.each_byte do |byte|
          if in_string
            if escaped
              escaped = false
            elsif byte == 0x5C # '\'
              escaped = true
            elsif byte == 0x22 # '"'
              in_string = false
            end
          else
            case byte
            when 0x22 # '"'
              in_string = true
            when 0x5B, 0x7B # '[', '{'
              depth += 1
              if depth > max_nesting_depth
                raise ArgumentError, "Maximum JSON nesting depth #{max_nesting_depth} exceeded"
              end
            when 0x5D, 0x7D # ']', '}'
              depth -= 1
              raise ArgumentError, "Unmatched JSON closing delimiter" if depth < 0
            end
          end
        end

        raise ArgumentError, "Unterminated JSON string or container" if in_string || depth != 0
      end

      # Checks Skir binary data positioned after the "skir" prefix.
      # Leaves bytes unchanged. Binary arrays and value-bearing enum wrappers add
      # one nesting level; scalar values have depth 0.
      sig { params(bytes: String, max_nesting_depth: Integer, start_position: Integer).void }
      def self.expect_binary_depth_within_limit(bytes, max_nesting_depth, start_position: 0)
        raise ArgumentError, "max_nesting_depth must be non-negative" if max_nesting_depth < 0

        stream = ByteStream.new(bytes, position: start_position)
        remaining = T.let([1], T::Array[Integer])

        until remaining.empty?
          last = T.must(remaining.last)
          if last == 0
            remaining.pop
            next
          end
          remaining[-1] = last - 1
          wire = stream.read_wire
          children = 0

          case wire
          when 232, 236
            skip_bytes(stream, 2)
          when 233, 237, 240
            skip_bytes(stream, 4)
          when 234, 238, 239, 241
            skip_bytes(stream, 8)
          when 235
            skip_bytes(stream, 1)
          when 243, 245
            length = Binary.decode_raw_number(stream).to_i
            raise ArgumentError, "Negative binary byte length" if length < 0

            skip_bytes(stream, length)
          when 247, 251..254
            children = 1
          when 248
            children = 2
          when 249
            children = 3
          when 250
            count = Binary.decode_raw_number(stream).to_i
            raise ArgumentError, "Negative binary element count" if count < 0

            children = count
          end

          if wire >= 246 && wire <= 254 && remaining.length > max_nesting_depth
            raise ArgumentError, "Maximum binary nesting depth #{max_nesting_depth} exceeded"
          end

          remaining.push(children) if children > 0
        end

        if stream.position != stream.buffer.bytesize
          raise ArgumentError, "Extra bytes after binary value"
        end
      end

      sig { params(stream: ByteStream, count: Integer).void }
      def self.skip_bytes(stream, count)
        if count < 0 || stream.position + count > stream.buffer.bytesize
          raise EOFError, "Unexpected end of Skir byte stream skipping #{count} bytes at #{stream.position}"
        end

        stream.position += count
      end
      private_class_method :skip_bytes
    end
  end
end
