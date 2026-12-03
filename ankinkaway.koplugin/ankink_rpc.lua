local json = require("rapidjson")
local logger = require("logger")

local RPC = {
    sock_path = "/tmp/ankink-bridge.sock",
    data_dir = "/mnt/us/anki_data",
    next_id = 1,
}

function RPC:ensureDaemon(plugin_dir)
    if self:ping() then
        return true
    end
    local bin = plugin_dir .. "/bin/ankink-bridge"
    os.execute(string.format(
        'mkdir -p "%s" && chmod +x "%s" && "%s" "%s" >/tmp/ankink-bridge.log 2>&1 &',
        self.data_dir, bin, bin, self.data_dir
    ))
    for _ = 1, 25 do
        os.execute("usleep 100000")
        if self:ping() then
            return true
        end
    end
    logger.warn("AnkInkAway: failed to connect to ankink-bridge")
    return false
end

function RPC:call(method, params)
    local ok_unix, unix = pcall(require, "socket.unix")
    if not ok_unix then
        return nil, "LuaSocket unix module unavailable"
    end
    local client = unix()
    client:settimeout(30)
    local ok, err = client:connect(self.sock_path)
    if not ok then
        client:close()
        return nil, err
    end
    local id = self.next_id
    self.next_id = self.next_id + 1
    local payload = json.encode({
        id = id,
        method = method,
        params = params or {},
    }) .. "\n"
    client:send(payload)
    local line, rerr = client:receive("*l")
    client:close()
    if not line then
        return nil, rerr
    end
    local decoded = json.decode(line)
    if not decoded or not decoded.ok then
        return nil, (decoded and decoded.error) or "RPC error"
    end
    return decoded.result
end

function RPC:ping()
    local res = self:call("ping")
    return res ~= nil
end

return RPC
