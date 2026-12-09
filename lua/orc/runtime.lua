local codec = require("orc.codec")
local process = require("orc.process")
local uv = require("luv")
local fs = require("orc.util").fs
local M = {}
local serial = 0

local function source_root()
	local source = debug.getinfo(1, "S").source:sub(2)
	local file = assert(uv.fs_realpath(source))
	return fs.dirname(fs.dirname(fs.dirname(file)))
end

---@class orc.Runtime: orc.ProcessDefaults, orc.ProcessDriver
---@field root string Absolute plugin root, resolved through symlinks.
---@field null userdata JSON null sentinel.
---@field read fun(path:string):string?,string?
---@field tail fun(path:string,bytes:integer):string?,string? Read at most bytes from EOF, discarding a truncated first line.
---@field write fun(path:string,text:string) Atomically replace a file; throw on failure.
---@field append fun(path:string,line:string) Append one newline-terminated record of at most 4096 bytes in one write; throw on failure.
---@field mkdir fun(path:string) Create parent directories; throw on failure.
---@field mkdir_lock fun(path:string):boolean Atomically create a private lock directory; false if it exists, throw on other errors.
---@field rmdir fun(path:string) Remove an empty directory only; throw when nonempty or otherwise unsuccessful.
---@field remove fun(path:string) Remove a file or directory tree without following links inside it; missing paths are allowed.
---@field list fun(path:string):string[] Sorted entries; missing directories yield an empty list.
---@field exists fun(path:string):boolean
---@field path fun(...:string):string Join and normalize path components.
---@field abspath fun(path:string,base?:string):string
---@field encode fun(value:unknown):string
---@field decode fun(text:string):any
---@field now fun():string UTC RFC3339 timestamp.
---@field clock fun():number Monotonic milliseconds.

---@class orc.RuntimeOptions
---@field root? string Override the plugin location for a fixture.
---@field cwd? string Override the working directory.
---@field env? table<string,string|number|false> Environment overrides, merged with the current process.

---Create an isolated runtime. Tests can replace methods on the returned table.
---@param opts? orc.RuntimeOptions
---@return orc.Runtime
function M.new(opts)
	opts = opts or {}
	local env = assert(uv.os_environ())
	for name, value in pairs(opts.env or {}) do
		env[name] = value ~= false and tostring(value) or nil
	end
	local rt = {
		root = opts.root or source_root(),
		cwd = opts.cwd or assert(uv.cwd()),
		env = env,
		null = codec.null,
	}
	local driver = process.new(rt)
	rt.exec = driver.exec
	rt.interactive = driver.interactive
	rt.replace = driver.replace
	rt.async = driver.async
	rt.stream = driver.stream
	rt.sleep = driver.sleep

	rt.path = function(...)
		return fs.normalize(fs.joinpath(...))
	end
	rt.abspath = function(path, base)
		if path == "~" or path:sub(1, 2) == "~/" then
			path = rt.path(assert(rt.env.HOME, "HOME is not set"), path:sub(3))
		end
		return path:sub(1, 1) == "/" and fs.normalize(path) or rt.path(base or rt.cwd, path)
	end
	rt.encode = codec.encode
	rt.decode = codec.decode
	rt.now = function()
		return os.date("!%Y-%m-%dT%H:%M:%SZ")
	end
	rt.clock = function()
		return uv.hrtime() / 1000000
	end
	rt.read = function(path)
		local fd, err = uv.fs_open(path, "r", 0)
		if not fd then
			return nil, err
		end
		local stat, stat_err = uv.fs_fstat(fd)
		if not stat then
			uv.fs_close(fd)
			return nil, stat_err
		end
		local data, read_err = uv.fs_read(fd, stat.size, 0)
		local closed, close_err = uv.fs_close(fd)
		if not closed then
			return nil, close_err
		end
		return data, read_err
	end
	rt.tail = function(path, bytes)
		local fd, err = uv.fs_open(path, "r", 0)
		if not fd then
			return nil, err
		end
		local stat, stat_err = uv.fs_fstat(fd)
		if not stat then
			uv.fs_close(fd)
			return nil, stat_err
		end
		local offset = math.max(0, stat.size - bytes)
		local data, read_err = uv.fs_read(fd, math.min(bytes, stat.size), offset)
		local closed, close_err = uv.fs_close(fd)
		if not closed then
			return nil, close_err
		end
		if data and offset > 0 then
			data = data:match("\n(.*)$") or ""
		end
		return data, read_err
	end
	rt.exists = function(path)
		return uv.fs_stat(path) ~= nil
	end
	rt.mkdir = function(path)
		assert(type(path) == "string" and path ~= "", "mkdir needs a path")
		local created, err, code = uv.fs_mkdir(path, 493)
		if code == "ENOENT" then
			rt.mkdir(fs.dirname(path))
			created, err, code = uv.fs_mkdir(path, 493)
		end
		if code == "EEXIST" then
			local stat = uv.fs_stat(path)
			if stat and stat.type == "directory" then
				return
			end
		end
		if not created then
			error("cannot create directory: " .. (err or path), 0)
		end
	end
	rt.mkdir_lock = function(path)
		local created, err, code = uv.fs_mkdir(path, 448)
		if created then
			return true
		end
		if code == "EEXIST" then
			return false
		end
		error(err, 0)
	end
	rt.write = function(path, text)
		rt.mkdir(fs.dirname(path))
		serial = serial + 1
		local temporary = path .. ".tmp." .. uv.os_getpid() .. "." .. serial
		---@type integer?
		local fd = assert(uv.fs_open(temporary, "wx", 384))
		local ok, err = pcall(function()
			---@cast fd -nil
			local offset = 0
			while offset < #text do
				local written = assert(uv.fs_write(fd, text:sub(offset + 1), offset))
				assert(written > 0, "file write made no progress")
				offset = offset + written
			end
			assert(uv.fs_fsync(fd))
			assert(uv.fs_close(fd))
			fd = nil
			assert(uv.fs_rename(temporary, path))
		end)
		if not ok then
			if fd then
				uv.fs_close(fd)
			end
			uv.fs_unlink(temporary)
			error(err, 0)
		end
	end
	rt.remove = function(path)
		path = path:gsub("(.)/+$", "%1")
		local stat, err, code = uv.fs_lstat(path)
		if not stat then
			if code ~= "ENOENT" then
				error(err, 0)
			end
			return
		end
		if stat.type == "directory" then
			for _, name in ipairs(rt.list(path)) do
				rt.remove(fs.joinpath(path, name))
			end
			assert(uv.fs_rmdir(path))
		else
			assert(uv.fs_unlink(path))
		end
	end
	rt.rmdir = function(path)
		assert(uv.fs_rmdir(path))
	end
	rt.append = function(path, line)
		assert(
			type(line) == "string" and #line > 0 and #line <= 4096,
			"append needs a record of 1-4096 bytes"
		)
		assert(
			line:sub(-1) == "\n" and not line:sub(1, -2):find("\n", 1, true),
			"append needs one newline-terminated record"
		)
		rt.mkdir(fs.dirname(path))
		local fd = assert(uv.fs_open(path, "a", 384))
		local written, write_error = uv.fs_write(fd, line, -1)
		local closed, close_error = uv.fs_close(fd)
		assert(written == #line, write_error or "short append write")
		assert(closed, close_error)
	end
	rt.list = function(path)
		local request, err = uv.fs_scandir(path)
		if not request then
			if err and err:find("ENOENT", 1, true) then
				return {}
			end
			error(err, 0)
		end
		local entries = {}
		local name = uv.fs_scandir_next(request)
		while name do
			entries[#entries + 1] = name
			name = uv.fs_scandir_next(request)
		end
		table.sort(entries)
		return entries
	end
	return rt
end

return M
