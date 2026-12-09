---@meta luv

---@class orc.luv.SpawnOptions
---@field args? string[]
---@field env? string[]
---@field cwd? string
---@field uid? integer
---@field gid? integer
---@field verbatim? boolean
---@field detached? boolean
---@field hide? boolean
---@field stdio? uv.spawn.options.stdio[]

---@class orc.luv.SymlinkFlags
---@field dir? boolean
---@field junction? boolean

---@class orc.luv: uv
---@field constants table<string, integer>
---@field os_unsetenv fun(name:string): boolean?, uv.error.message?, uv.error.name?
---@field pipe fun(read_flags?:uv.pipe.read_flags, write_flags?:uv.pipe.write_flags): uv.pipe.fds?, uv.error.message?, uv.error.name?
---@field spawn fun(path:string, options:orc.luv.SpawnOptions, on_exit?:uv.spawn.on_exit): uv.uv_process_t?, integer|uv.error.message, uv.error.name?
local luv

---@param path string
---@return string?, uv.error.message?, uv.error.name?
---@overload fun(path:string, callback:uv.fs_realpath.callback): uv.uv_fs_t?, uv.error.message?, uv.error.name?
function luv.fs_realpath(path) end

---@param template string
---@return string?, uv.error.message?, uv.error.name?
---@overload fun(template:string, callback:uv.fs_mkdtemp.callback): uv.uv_fs_t?, uv.error.message?, uv.error.name?
function luv.fs_mkdtemp(template) end

---@param path string
---@return uv.fs_stat.result?, uv.error.message?, uv.error.name?
---@overload fun(path:string, callback:uv.fs_lstat.callback): uv.uv_fs_t?, uv.error.message?, uv.error.name?
function luv.fs_lstat(path) end

---@param path string
---@param new_path string
---@param flags? orc.luv.SymlinkFlags|integer
---@return boolean?, uv.error.message?, uv.error.name?
---@overload fun(path:string, new_path:string, callback:uv.fs_symlink.callback): uv.uv_fs_t?, uv.error.message?, uv.error.name?
---@overload fun(path:string, new_path:string, flags:orc.luv.SymlinkFlags|integer|nil, callback:uv.fs_symlink.callback): uv.uv_fs_t?, uv.error.message?, uv.error.name?
function luv.fs_symlink(path, new_path, flags) end

return luv
