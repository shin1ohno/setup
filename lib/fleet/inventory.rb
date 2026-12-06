# frozen_string_literal: true
#
# Fleet inventory, schema 3 (role split phase 4, plan section 1.1): the
# envelope home-monitor publishes at SSM /host-registry/inventory and the
# body inside it. CRuby only for the decode (zlib, base64, digest); the
# helpers below the decode use the Ruby subset mitamae's mruby shares, so a
# recipe may eval this file and call them on an already decoded body.
#
#   envelope: {"body": base64(gzip(body)), "encoding": "gzip+base64",
#              "format": "fleet-inventory", "schema": 3, "sha256": <hex of body>}
#   body:     {"machines": {key: {...}}, "schema": 3, "source": {...}}
#
# The SHA-256 is taken over the decompressed body bytes exactly as received;
# nothing is re-serialized before hashing.
module ::Fleet
  module Inventory
    # Body schemas setup accepts (N and N-1 once a schema N+1 exists).
    # roles/catalog.json carries the same list as inventory_schemas
    # (bin/fleet-catalog --check keeps them equal).
    ACCEPTED_SCHEMAS = [3].freeze
    PARAMETER = "/host-registry/inventory"

    class Error < StandardError; end
    class FormatError < Error; end
    class DigestMismatch < Error; end
    class SchemaUnsupported < Error; end

    def self.sha256(bytes)
      require "digest"
      Digest::SHA256.hexdigest(bytes)
    end

    # Envelope text -> {"bytes" => body bytes, "sha256" => hex, "body" => parsed}.
    def self.decode_envelope(text)
      require "base64"
      require "json"
      require "stringio"
      require "zlib"
      env = JSON.parse(text)
      raise FormatError, "not an inventory envelope" unless env.is_a?(Hash)
      raise FormatError, "unknown format #{env["format"].inspect}" unless env["format"] == "fleet-inventory"
      raise FormatError, "unknown encoding #{env["encoding"].inspect}" unless env["encoding"] == "gzip+base64"
      gz = Base64.strict_decode64(env["body"].to_s)
      bytes = Zlib::GzipReader.new(StringIO.new(gz)).read.b
      digest = sha256(bytes)
      raise DigestMismatch, "body sha256 #{digest} differs from the envelope's #{env["sha256"]}" unless digest == env["sha256"]
      body = parse_body(bytes)
      raise FormatError, "envelope schema #{env["schema"]} differs from the body's #{body["schema"]}" unless env["schema"] == body["schema"]
      { "bytes" => bytes, "sha256" => digest, "body" => body }
    rescue ArgumentError, Zlib::Error => e
      raise FormatError, "envelope body does not decode: #{e.message}"
    end

    def self.parse_body(bytes)
      require "json"
      body = JSON.parse(bytes)
      raise FormatError, "inventory body is not an object with machines" unless body.is_a?(Hash) && body["machines"].is_a?(Hash)
      check_schema(body)
      body
    end

    def self.check_schema(body)
      return if ACCEPTED_SCHEMAS.include?(body["schema"])
      raise SchemaUnsupported, "inventory schema #{body["schema"].inspect} is not in ACCEPTED_SCHEMAS #{ACCEPTED_SCHEMAS.inspect}"
    end

    # A file holding either an envelope or a plain body.
    def self.load(path)
      text = File.binread(path)
      require "json"
      parsed = JSON.parse(text)
      if parsed.is_a?(Hash) && parsed.key?("format")
        decode_envelope(text)
      else
        { "bytes" => text, "sha256" => sha256(text), "body" => parse_body(text) }
      end
    end

    # The pin's own shape: every reader accepts pin_schema 1 only (plan 1.4,
    # "Pin shape"), and the pin names this parameter.
    def self.check_pin_shape(pin)
      raise FormatError, "fleet/pin.json is not a fleet-pin (format #{pin["format"].inspect})" unless pin.is_a?(Hash) && pin["format"] == "fleet-pin"
      raise SchemaUnsupported, "fleet/pin.json pin_schema #{pin["pin_schema"].inspect} is not 1" unless pin["pin_schema"] == 1
      inv = pin["inventory"]
      raise FormatError, "fleet/pin.json names parameter #{(inv || {})["parameter"].inspect}, not #{PARAMETER}" unless inv.is_a?(Hash) && inv["parameter"] == PARAMETER
      pin
    end

    # Bytes against a fleet/pin.json hash: shape, digest, byte length and schema.
    def self.verify_pin(decoded, pin)
      check_pin_shape(pin)
      inv = pin["inventory"]
      raise DigestMismatch, "inventory sha256 #{decoded["sha256"]} differs from the pin's #{inv["sha256"]}" unless decoded["sha256"] == inv["sha256"]
      raise DigestMismatch, "inventory is #{decoded["bytes"].bytesize} bytes, the pin says #{inv["bytes"]}" unless decoded["bytes"].bytesize == inv["bytes"]
      raise SchemaUnsupported, "pin schema #{inv["schema"]} differs from the body's #{decoded["body"]["schema"]}" unless inv["schema"] == decoded["body"]["schema"]
      decoded
    end

    def self.pushed?(m)
      m["managed"] == true && (m["state"] == "active" || m["state"] == "draining") &&
        m["converge"].is_a?(Hash) && m["converge"]["mode"] == "push"
    end

    # Machines the orchestrator pushes, in key order.
    def self.push_set(body)
      body["machines"].keys.sort.select { |k| pushed?(body["machines"][k]) }
    end

    def self.canaries(body)
      push_set(body).select { |k| body["machines"][k]["ring"] == "canary" }
    end
  end
end
