local ffi = require("ffi")

ffi.cdef([[
	typedef struct TSParser TSParser;
	typedef struct TSLanguage TSLanguage;
	typedef struct TSTree TSTree;
	typedef struct { uint32_t row; uint32_t column; } TSPoint;
	typedef struct {
		uint32_t context[4];
		const void *id;
		const TSTree *tree;
	} TSNode;

	const TSLanguage *tree_sitter_lua(void);
	TSParser *ts_parser_new(void);
	void ts_parser_delete(TSParser *);
	bool ts_parser_set_language(TSParser *, const TSLanguage *);
	TSTree *ts_parser_parse_string(TSParser *, const TSTree *, const char *, uint32_t);
	void ts_tree_delete(TSTree *);
	TSNode ts_tree_root_node(const TSTree *);
	const char *ts_node_type(TSNode);
	bool ts_node_is_named(TSNode);
	bool ts_node_is_null(TSNode);
	bool ts_node_has_error(TSNode);
	TSPoint ts_node_start_point(TSNode);
	TSPoint ts_node_end_point(TSNode);
	uint32_t ts_node_child_count(TSNode);
	TSNode ts_node_child(TSNode, uint32_t);
	TSNode ts_node_child_by_field_name(TSNode, const char *, uint32_t);
]])

local function load_library(path, hint)
	local ok, library = pcall(ffi.load, path)
	assert(ok, "coverage: " .. hint .. " (" .. tostring(library) .. ")")
	return library
end

local support = assert(debug.getinfo(1, "S").source:sub(2):match("^(.*/)"))
local extension = ffi.os == "OSX" and ".dylib" or ".so"
local libraries = {
	core = load_library("tree-sitter", "install standalone libtree-sitter"),
	grammar = load_library(
		support .. "../../.scratch/coverage-parser/tree-sitter-lua" .. extension,
		"build the Lua grammar with sh test/support/install-coverage-parser.sh"
	),
}
local ts = libraries.core

---@class OrcCoverageNode
---@field private node ffi.cdata*
---@field private tree ffi.cdata*
local Node = {}
Node.__index = Node

local function wrap(node, tree)
	return setmetatable({ node = node, tree = tree }, Node)
end

---@return string
function Node:type()
	return ffi.string(ts.ts_node_type(self.node))
end

---@return boolean
function Node:named()
	return ts.ts_node_is_named(self.node)
end

---@return boolean
function Node:has_error()
	return ts.ts_node_has_error(self.node)
end

---@return integer row Zero-based source row.
function Node:start()
	return ts.ts_node_start_point(self.node).row
end

---@return integer start_row, integer start_column, integer end_row, integer end_column Zero-based rows and byte columns.
function Node:range()
	local first, last = ts.ts_node_start_point(self.node), ts.ts_node_end_point(self.node)
	return first.row, first.column, last.row, last.column
end

---@param name string
---@return OrcCoverageNode?
function Node:field(name)
	local node = ts.ts_node_child_by_field_name(self.node, name, #name)
	if not ts.ts_node_is_null(node) then
		return wrap(node, self.tree)
	end
end

---@return fun(): OrcCoverageNode?
function Node:iter_children()
	local index, count = 0, ts.ts_node_child_count(self.node)
	return function()
		if index < count then
			local node = ts.ts_node_child(self.node, index)
			index = index + 1
			return wrap(node, self.tree)
		end
	end
end

local M = {}

---@param source string
---@return OrcCoverageNode root The root of a new syntax tree, including recoverable parse errors.
function M.parse(source)
	local parser = ts.ts_parser_new()
	assert(parser ~= nil, "coverage: could not allocate Lua parser")
	ffi.gc(parser, ts.ts_parser_delete)
	assert(
		ts.ts_parser_set_language(parser, libraries.grammar.tree_sitter_lua()),
		"coverage: libtree-sitter does not support the Lua grammar ABI"
	)
	local tree = ts.ts_parser_parse_string(parser, nil, source, #source)
	ts.ts_parser_delete(ffi.gc(parser, nil))
	assert(tree ~= nil, "coverage: could not parse Lua source")
	ffi.gc(tree, function(owned)
		libraries.core.ts_tree_delete(owned)
	end)
	return wrap(ts.ts_tree_root_node(tree), tree)
end

return M
