local ffi = require("ffi")
local found_json, new_decoder = pcall(require, "lunajson.decoder")
assert(found_json, "orc codec requires lunajson 1.2.3-1: " .. tostring(new_decoder))
local new_encoder = require("lunajson.encoder")

ffi.cdef([[
unsigned char *SHA256(const unsigned char *data, size_t length, unsigned char *digest);
int EVP_EncodeBlock(unsigned char *out, const unsigned char *data, int length);
]])

local found_crypto, crypto = pcall(ffi.load, "crypto")
if not found_crypto and ffi.os == "Linux" then
	found_crypto, crypto = pcall(ffi.load, "libcrypto.so.3")
end
assert(found_crypto, "orc codec requires OpenSSL libcrypto: " .. tostring(crypto))

local M = {}
local object_metatable = {}
local max_depth = 1000
local max_json_bytes = 16 * 1024 * 1024
local max_json_structure = 65536
local backslash_escape = "\\(.)(%x?%x?%x?%x?)()"

---Identity sentinel for an explicit JSON null.
---@type userdata
M.null = newproxy(false)

---Create an empty table that encodes as a JSON object.
---@return table
function M.empty_object()
	return setmetatable({}, object_metatable)
end

---Check whether a value is an unmarked table with consecutive integer keys starting at 1.
---@param value unknown
---@return boolean
function M.islist(value)
	if type(value) ~= "table" or getmetatable(value) == object_metatable then
		return false
	end
	local length, count = #value, 0
	for key in next, value do
		if type(key) ~= "number" or key < 1 or key > length or key % 1 ~= 0 then
			return false
		end
		count = count + 1
	end
	return count == length
end

local function prepare(value, depth)
	if type(value) ~= "table" then
		return value
	end
	assert(depth < max_depth, "orc codec: too deeply nested JSON table or cycle")
	local copy = {}
	local list = M.islist(value)
	if list then
		copy[0] = #value
	end
	for key, item in next, value do
		assert(list or type(key) == "string", "orc codec: JSON object keys must be strings")
		copy[key] = prepare(item, depth + 1)
	end
	return copy
end

---Encode a JSON value. Plain empty tables are arrays.
---@param value unknown
---@return string
function M.encode(value)
	if value == nil then
		value = M.null
	end
	local encoded = new_encoder()(prepare(value, 0), M.null)
	encoded = encoded:gsub(backslash_escape, function(escape, suffix)
		return "\\" .. escape .. (escape == "u" and suffix:lower() or suffix)
	end)
	return (encoded:gsub("\127", "\\u007f"))
end

local function restore_shape(value)
	if type(value) == "table" then
		if value[0] ~= nil then
			value[0] = nil
		else
			setmetatable(value, object_metatable)
		end
		for _, item in next, value do
			restore_shape(item)
		end
	elseif type(value) == "number" then
		assert(math.abs(value) < math.huge, "orc codec: JSON number exceeds Lua's numeric range")
	end
end

local function check_structure(text)
	local cost, escaped, in_string = 0, 0, false
	for position, token in text:gmatch('()(["\\%[{,:])') do
		if position > escaped then
			if token == '"' then
				in_string = not in_string
			elseif in_string then
				if token == "\\" then
					escaped = position + 1
				end
			elseif token ~= "\\" then
				cost = cost + (token == "[" and 2 or 1)
				assert(cost <= max_json_structure, "orc codec: JSON structure exceeds 65536 units")
			end
		end
	end
end

---Decode one complete JSON document, raising an error for invalid input.
---@param text string
---@return any
function M.decode(text)
	assert(type(text) == "string", "orc codec: expected JSON text")
	assert(#text <= max_json_bytes, "orc codec: JSON document exceeds 16 MiB")
	check_structure(text)
	for escape, digits, following in text:gmatch(backslash_escape) do
		if escape == "u" and digits:match("^[dD][89a-bA-B]%x%x$") then
			assert(
				text:sub(following, following + 5):match("^\\u[dD][c-fC-F]%x%x$"),
				"orc codec: unpaired JSON Unicode surrogate"
			)
		end
	end
	local value = new_decoder()(text, nil, M.null, true)
	restore_shape(value)
	return value
end

---Return the lowercase SHA-256 digest of the supplied bytes.
---@param bytes string
---@return string
function M.sha256(bytes)
	local digest = ffi.new("unsigned char[32]")
	assert(crypto.SHA256(bytes, #bytes, digest) ~= nil, "orc codec: SHA-256 failed")
	local hex = ffi.string(digest, 32):gsub(".", function(byte)
		return string.format("%02x", byte:byte())
	end)
	return hex
end

---Encode bytes as standard padded Base64 without line breaks.
---@param bytes string
---@return string
function M.base64(bytes)
	local size = 4 * math.ceil(#bytes / 3)
	assert(size < 2147483647, "orc codec: Base64 output exceeds libcrypto's int range")
	local output = ffi.new("unsigned char[?]", size + 1)
	local length = crypto.EVP_EncodeBlock(output, bytes, #bytes)
	assert(length == size, "orc codec: Base64 encoding failed")
	return ffi.string(output, length)
end

return M
