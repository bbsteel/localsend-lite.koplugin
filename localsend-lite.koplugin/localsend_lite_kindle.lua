local KindleNetwork = {}
local FIREWALL_COMMAND_TIMEOUT = 4

function KindleNetwork.wifiAddress(interface)
    local network_info = require("ffi/netinfo"):new()
    local success, interfaces = pcall(network_info.retrieve, network_info)
    network_info:free()
    assert(success, interfaces)
    for _, network_interface in ipairs(interfaces) do
        if network_interface.name == interface and network_interface.ipv4 then
            return network_interface.ipv4:match("^[%d.]+")
        end
    end
end

local function waitForProcess(process_id, timeout, wait_on_ui)
    if not process_id then return false, "could not start subprocess" end
    local ffi = require("ffi")
    local ffi_util = require("ffi/util")
    local socket = require("socket")
    local waiting_coroutine = wait_on_ui and coroutine.running()
    local ui_manager = waiting_coroutine and require("ui/uimanager")

    local process_status = ffi.new("int[1]")
    local deadline = socket.gettime() + timeout
    while true do
        local finished_process = ffi.C.waitpid(process_id, process_status, ffi.C.WNOHANG)
        if finished_process == process_id then
            if process_status[0] == 0 then return true end
            return false, "wait status " .. process_status[0]
        elseif finished_process < 0 then
            return false, "waitpid failed"
        end
        if socket.gettime() >= deadline then
            ffi_util.terminateSubProcess(process_id)
            if ui_manager then
                local function reapProcess()
                    if not ffi_util.isSubProcessDone(process_id) then ui_manager:scheduleIn(0.1, reapProcess) end
                end
                reapProcess()
            else
                ffi_util.isSubProcessDone(process_id, true)
            end
            return false, "timed out after " .. timeout .. " seconds"
        end
        if waiting_coroutine then
            ui_manager:scheduleIn(0.02, function()
                local resumed, failure = coroutine.resume(waiting_coroutine)
                if not resumed then require("logger").warn("LocalSend Lite firewall", failure) end
            end)
            coroutine.yield()
        else
            socket.sleep(0.02)
        end
    end
end

local BATCH_HELPERS = [[
r1() { iptables "$1" INPUT -i "$2" -d "$3" -p tcp --dport "$4" -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT; }
r2() { iptables "$1" OUTPUT -o "$2" -s "$3" -p tcp --sport "$4" -m conntrack --ctstate ESTABLISHED -j ACCEPT; }
r3() { iptables "$1" INPUT -i "$2" -d "$6" -p udp --dport "$5" -j ACCEPT; }
r4() { iptables "$1" OUTPUT -o "$2" -s "$3" -d "$6" -p udp --dport "$5" -j ACCEPT; }
]]

local OPEN_BATCH_SCRIPT = BATCH_HELPERS .. [[
r1 -I "$@" || exit 1
r2 -I "$@" || { r1 -D "$@"; exit 1; }
r3 -I "$@" || { r2 -D "$@"; r1 -D "$@"; exit 1; }
r4 -I "$@" || { r3 -D "$@"; r2 -D "$@"; r1 -D "$@"; exit 1; }
]]

local CLOSE_BATCH_SCRIPT = BATCH_HELPERS .. [[
ok=0
r4 -D "$@" || ok=1
r3 -D "$@" || ok=1
r2 -D "$@" || ok=1
r1 -D "$@" || ok=1
exit "$ok"
]]

local function runIptablesBatch(script, interface, address, transfer_port, discovery_port, group, timeout, wait_on_ui)
    local ffi = require("ffi")
    local command_arguments = {
        "/bin/sh", "-c", script, "localsend-lite",
        interface, address, tostring(transfer_port), tostring(discovery_port), group,
    }
    local process_id = require("ffi/util").runInSubProcess(function()
        ffi.C.execl(command_arguments[1], unpack(command_arguments, 1, #command_arguments + 1))
        ffi.C._exit(127)
    end)
    return waitForProcess(process_id, timeout, wait_on_ui)
end

function KindleNetwork.openFirewall(interface, address, transfer_port, discovery_port, group, iptables, diagnostic)
    if not iptables then
        local batch_timeout = FIREWALL_COMMAND_TIMEOUT * 4 + 2
        local opened, failure = runIptablesBatch(OPEN_BATCH_SCRIPT,
            interface, address, transfer_port, discovery_port, group, batch_timeout, true)
        if not opened then
            if diagnostic then diagnostic("firewall.rule.failed", "-I", "batch", failure) end
            return nil, "Could not open the LocalSend ports on the Kindle Wi-Fi firewall"
        end
        local open = true
        return function()
            if not open then return end
            open = false
            local removed = runIptablesBatch(CLOSE_BATCH_SCRIPT,
                interface, address, transfer_port, discovery_port, group, batch_timeout, true)
            if not removed then require("logger").warn("LocalSend Lite could not remove all Kindle firewall rules") end
            return removed
        end
    end

    local rules = {
        { "INPUT", "-i", interface, "-d", address, "-p", "tcp", "--dport", tostring(transfer_port),
            "-m", "conntrack", "--ctstate", "NEW,ESTABLISHED", "-j", "ACCEPT" },
        { "OUTPUT", "-o", interface, "-s", address, "-p", "tcp", "--sport", tostring(transfer_port),
            "-m", "conntrack", "--ctstate", "ESTABLISHED", "-j", "ACCEPT" },
        { "INPUT", "-i", interface, "-d", group, "-p", "udp", "--dport", tostring(discovery_port),
            "-j", "ACCEPT" },
        { "OUTPUT", "-o", interface, "-s", address, "-d", group, "-p", "udp",
            "--dport", tostring(discovery_port), "-j", "ACCEPT" },
    }
    local applied_rules = {}
    local function removeRules(wait_on_ui)
        local removed = true
        for index = #applied_rules, 1, -1 do
            local rule = applied_rules[index]
            local success, failure = iptables("-D", rule, wait_on_ui)
            if not success then
                removed = false
                if diagnostic then diagnostic("firewall.rule.failed", "-D", rule[1], failure) end
            end
            applied_rules[index] = nil
        end
        return removed
    end
    local function closeFirewall()
        if #applied_rules == 0 then return end
        local removed = removeRules(true)
        if not removed then require("logger").warn("LocalSend Lite could not remove all Kindle firewall rules") end
        return removed
    end
    for _, rule in ipairs(rules) do
        local success, failure = iptables("-I", rule, true)
        if not success then
            if diagnostic then diagnostic("firewall.rule.failed", "-I", rule[1], failure) end
            closeFirewall()
            return nil, "Could not open the LocalSend ports on the Kindle Wi-Fi firewall"
        end
        applied_rules[#applied_rules + 1] = rule
    end
    return closeFirewall
end

return KindleNetwork
