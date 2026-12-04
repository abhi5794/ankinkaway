local json = require("rapidjson")
local logger = require("logger")
local socket = require("socket")

local RPC = {
    host = "127.0.0.1",
    port = 47321,
    data_dir = "/mnt/us/anki_data",
    next_id = 1,
}

function RPC:ensureDaemon(plugin_dir)
    local ok, err = self:ping()
    if ok then
        return true
    end
    local src = plugin_dir .. "/bin/ankink-bridge"
    local bin = "/tmp/ankink-bridge"
    os.execute(string.format(
            'mkdir -p "%s" && rm -f "%s" && cp -f "%s" "%s" >/tmp/ankink-bridge.log 2>&1 && chmod +x "%s" >>/tmp/ankink-bridge.log 2>&1 && ([ -f /mnt/us/koreader/data/ca-bundle.crt ] && export SSL_CERT_FILE=/mnt/us/koreader/data/ca-bundle.crt; "%s" "%s" >>/tmp/ankink-bridge.log 2>&1) &',
            self.data_dir, bin, src, bin, bin, bin, self.data_dir
        ))
    local last_err = err
    for _ = 1, 25 do
        socket.sleep(0.1)
        ok, last_err = self:ping()
        if ok then
            return true
        end
    end
    logger.warn("AnkInkAway: failed to connect to ankink-bridge:", last_err)
    return false, last_err
end

function RPC:call(method, params, timeout)
    local client, cerr = socket.tcp()
    if not client then
        return nil, cerr or "LuaSocket tcp unavailable"
    end
    client:settimeout(timeout or 30)
    local ok, err = client:connect(self.host, self.port)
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
    local sent, serr = client:send(payload)
    if not sent then
        client:close()
        return nil, serr
    end
    local line, rerr = client:receive("*l")
    client:close()
    if not line then
        return nil, rerr
    end
    local dok, decoded = pcall(json.decode, line)
    if not dok or not decoded or not decoded.ok then
        return nil, (dok and decoded and decoded.error) or "RPC error"
    end
    return decoded.result
end

function RPC:ping()
    local res, err = self:call("ping")
    return res ~= nil, err
end

return RPC
