pcall(function() log.info("[LUA Face System] 脚本开始加载") end)

local MOD_NAME    = "LUA Face System"
local MOD_VERSION = "1.1.0"
local DATA_DIR    = "LUAFaceSystem/"
local CONFIG_PATH = DATA_DIR .. "face_config.json"
local BACKUP_PATH = DATA_DIR .. "face_config.old.json"
local REPORT_PATH = DATA_DIR .. "probe_report.json"
local CONFIG_VERSION = 18

-- ★ 写文件容错：子目录不存在时 REF 写不进去（这就是 1.0.1 / 1.0.2 “加载即失败”的元凶）
local function write_json(path, tbl)
    local ok, ret = pcall(json.dump_file, path, tbl)
    if not ok then return false end
    if ret == false then return false end
    return true
end

-- 先写子目录，失败则退到 data 根目录，返回：实际路径, 是否回退
local function write_conf(path, tbl)
    if write_json(path, tbl) then return path, false end
    local flat = "LUAFaceSystem_" .. (string.match(path, "([^/]+)$") or "face_config.json")
    if write_json(flat, tbl) then return flat, true end
    return nil, false
end

local SCALE_STEP = 0.2
local SCALE_MAX  = 5.0
local function snap_scale(v)
    if type(v) ~= "number" then return 1.0 end
    if v < 0 then v = 0 end
    if v > SCALE_MAX then v = SCALE_MAX end
    return math.floor(v / SCALE_STEP + 0.5) * SCALE_STEP
end

local FACE_PART_NAME = "face_base"
local ENTRY_PRIMARY   = "EndUpdateEffect"
local ENTRY_FALLBACKS = { "UpdateJointExpression", "PrepareRendering" }
local NON_FACE_KEYWORDS = { "hair", "saya", "swd", "voice", "sensor", "message", "lobby", "camera" }

local PAUSE_ON_FAIL      = 45
local MAX_WRITE_FAIL     = 3
local MAX_FAIL_STREAK    = 200
local BLINK_BONE         = "L_Up_Eyelib"
local MAX_CHARS          = 4
local FORCE_WRITE_EVERY  = 30      -- 每 N 帧强制写一次
local WRITE_EPS          = 1e-6    -- 变化阈值
local SCAN_INTERVAL      = 0       -- 0 = 不做定时场景扫描
local SCAN_INTERVAL_IDLE = 1200    -- 仅在“完全没有有效角色”时才兜底扫描（帧，约 9 秒）
local STAT_INTERVAL      = 300     -- 统计日志间隔（帧）
local STICKY_FRAMES      = 120     -- 角色暂时丢失时保留上一次映射的最大帧数（防抖动）
local QUIET_TIMEOUT      = 90      -- 关节连续多少帧"既不变、也不被引擎改写"就判定为安静
local QUIET_WRITE_EVERY  = 15      -- 队友：安静关节回看间隔（开销优先）
local QUIET_EVERY_LOCAL  = 3       -- v1.1.0 方案A：本地/过场/预览角色回看间隔（响应优先，≈0.02~0.05 秒）
local ANALYZE_BUDGET     = 1       -- v1.1.0 分帧预算：每轮刷新最多重新分析几个角色
local SIG_REMOTE_EVERY   = 5       -- 队友部件签名：每 5 帧才查 1 个（本地/过场/预览照旧每轮）
local KIND_RANK = { ["local"] = 4, ["event"] = 4, ["preview"] = 3, ["remote"] = 2, ["scene"] = 1 }

local FACE_ROOT_CHAIN = { "Root", "Spine_01", "Neck_00", "Head_00" }
local FACE_JOINTS = {
    "Root","Spine_01","Neck_00","Head_00",
    "L_Make_Eye","L_Up_Eyelib","L_Lo_Eyelib","L_Corner_Eyelib","L_Eye",
    "R_Make_Eye","R_Eye","R_Up_Eyelib","R_Lo_Eyelib","R_Corner_Eyelib",
    "Make_Nose","L_Nose","R_Nose",
    "R_Cheek_00","L_Cheek_00","R_Cheek_01","R_Cheek_02","L_Cheek_01","L_Cheek_02",
    "Make_Mouth","L_Corner_Mouth","R_Corner_Mouth",
    "L_Up_Mouth_00","L_Up_Mouth_01","Up_Mouth","R_Up_Mouth_00","R_Up_Mouth_01",
    "L_Lo_Mouth_00","L_Lo_Mouth_01","Lo_Mouth","R_Lo_Mouth_00","R_Lo_Mouth_01",
    "L_SmileLine_00","L_SmileLine_01","R_SmileLine_00","R_SmileLine_01",
    "L_UnderMouth_00","L_UnderMouth_01","UnderMouth","R_UnderMouth_00","R_UnderMouth_01",
    "Jaw_00","Jaw_01","Chin","Throat",
    "Brow","L_Brow_00","L_Brow_01","R_Brow_00","R_Brow_01",
}
local EXPR_JOINTS = {}
for _, n in ipairs(FACE_JOINTS) do
    local is_root = false
    for _, r in ipairs(FACE_ROOT_CHAIN) do if r == n then is_root = true end end
    if not is_root then table.insert(EXPR_JOINTS, n) end
end

local GROUP_OF = {}
for _, n in ipairs({ "L_Up_Eyelib","L_Lo_Eyelib","L_Corner_Eyelib","R_Up_Eyelib","R_Lo_Eyelib","R_Corner_Eyelib" }) do
    GROUP_OF[n] = "eyelid"
end
for _, n in ipairs({ "Brow","L_Brow_00","L_Brow_01","R_Brow_00","R_Brow_01" }) do
    GROUP_OF[n] = "brow"
end

local CANDIDATE_COMPONENTS = {
    "via.render.Mesh", "via.motion.Motion",
    "snow.player.PlayerFaceMotionChanger", "snow.player.PlayerCharaMake",
    "snow.player.PlayerCharaMakeNN", "snow.player.PlayerMaterialCtrlCharaMake",
    "snow.player.PlayerUserDataPartsHelm", "snow.player.PlayerMotionControl",
}
local CANDIDATE_TYPES = {
    "via.render.Mesh", "via.Transform", "snow.player.PlayerManager",
    "snow.player.PlayerFaceMotionChanger", "snow.player.PlayerCharaMake",
    "snow.player.PlayerMotionControl", "via.motion.Motion",
}

-- ============================== 状态 ==============================
local type_cache = {}
local state = {
    enable = true, auto = true,
    target_match = "auto", joints = "expr",
    write_pos_delta = true, write_rotation = false,
    write_every_frame = true,          -- ★ 每帧必写（1.0.1 语义）；false=只在数值变化时写
    enable_multiplayer = true,         -- ★ 是否处理联机队友（UI："启用"下面的开关）
    miss_ttl = 3.0,                    -- ★ "没有自带脸"的角色多久后重试一次（秒）
    hit_ttl = 10.0,                    -- ★ 分析成功后的缓存有效期（秒）
    scale_blink = 2.0, scale_brow = 2.0, scale_expr = 2.0,
    hide_face = false, hide_hair = false,
    rescan_interval = 120,
    log_stats = true,
    frame = 0,
    pause_frames = 0, fail_streak = 0,
    last_msg = "",
    bind_ok = 0, bind_total = 0, write_fail = 0, bind_missing = {},
    entry_chosen = ENTRY_PRIMARY, entry_count = {},
    chars = {}, char_order = {}, char_count = 0,
    scene_chars = {}, last_desc_sig = nil, dumped = {},
    debug_structure = false,
    dirty = true,
    base_src_logged = false,
    hide_keys = {},
    no_face_warned = false,
    blink_now = 0, blink_max = 0,
    conf_dirty = false, slider_ok = nil, slider_fmt_ok = nil,
    vec_mut_ok = nil,                 -- Vector3f 复用是否可用
    dst_owner = {},                   -- 目标部件 -> 归属角色 key（同一目标只允许一个角色写）
    stale_frames = 0,                 -- 角色丢失后的保留计数
    last_drop_sig = nil,              -- 去重日志去抖
    dbg = { rev = 0, overwrite = 0, jump = 0, last_mag = nil, last_dir = nil, wrote = nil, wrote_frame = -1 },
    st = { reads = 0, writes = 0, skips = 0, frames = 0 },
    last_fail_log = -9999,
}
local log_ring = {}
local function note(s)
    state.last_msg = s
    table.insert(log_ring, s)
    if #log_ring > 120 then table.remove(log_ring, 1) end
    log.info("[" .. MOD_NAME .. "] " .. s)
end

-- ============================== 基础工具 ==============================
local function try(fn, ...)
    local ok, ret = pcall(fn, ...)
    if ok then return ret end
    return nil
end

local function now_ms()
    local ok, t = pcall(function() return os.clock() end)
    if ok and type(t) == "number" then return t * 1000 end
    return nil
end

local function record_phase(st, n_key, ms_key, max_key, t0)
    if t0 == nil then return end
    local dt = (now_ms() or t0) - t0
    st[n_key] = (st[n_key] or 0) + 1
    st[ms_key] = (st[ms_key] or 0) + dt
    if dt > (st[max_key] or 0) then st[max_key] = dt end
end

-- ============================================================================
--  分相位计时（借鉴差分管理器 ArmorVariantManager_Core\Profiler.lua 的用法）
--  记录每个相位的：次数 / 累计ms / 峰值ms /（可选）引擎调用数
-- ============================================================================
local Prof = { phases = {}, order = {}, frames = 0 }
local function prof_phase(name)
    local p = Prof.phases[name]
    if p == nil then
        p = { n = 0, ms = 0, max = 0, calls = 0 }
        Prof.phases[name] = p
        Prof.order[#Prof.order + 1] = name
    end
    return p
end
local function prof_begin() return now_ms() end
local function prof_finish(name, t0, calls)
    if t0 == nil then return end
    local p = prof_phase(name)
    local dt = (now_ms() or t0) - t0
    p.n = p.n + 1
    p.ms = p.ms + dt
    if dt > p.max then p.max = dt end
    p.calls = p.calls + (calls or 0)
end
local function prof_count(name, calls)
    local p = prof_phase(name)
    p.calls = p.calls + (calls or 1)
end
local function prof_report()
    local f = math.max(Prof.frames, 1)
    note(string.format("[性能] 统计帧数=%d", Prof.frames))
    for _, name in ipairs(Prof.order) do
        local p = Prof.phases[name]
        note(string.format("    %-12s 帧均=%.3fms  峰值=%.3fms  次数=%d  调用/次=%.1f",
            tostring(name), p.ms / f, p.max, p.n, p.n > 0 and (p.calls / p.n) or 0))
    end
end
local function prof_reset()
    Prof.phases, Prof.order, Prof.frames = {}, {}, 0
end

local function is_alive(o)
    if o == nil then return false end
    return try(function() return sdk.is_managed_object(o) end) == true
end

local function get_type(name)
    if type_cache[name] == nil then
        type_cache[name] = try(function() return sdk.find_type_definition(name) end) or false
    end
    if type_cache[name] == false then return nil end
    return type_cache[name]
end

local function get_comp(obj, type_name)
    if not is_alive(obj) then return nil end
    local td = get_type(type_name)
    if td == nil then return nil end
    local rt = try(function() return td:get_runtime_type() end)
    if rt == nil then return nil end
    return try(function() return obj:call("getComponent(System.Type)", rt) end)
end

local function obj_of(tf) return try(function() return tf:call("get_GameObject") end) end
local function name_of(obj)
    if not is_alive(obj) then return nil end
    return try(function() return obj:call("get_Name") end)
end

local function iter_children(tf)
    local out = {}
    if tf == nil then return out end
    local child = try(function() return tf:call("get_Child") end)
    local guard = 0
    while child and guard < 512 do
        local obj = obj_of(child)
        table.insert(out, { tf = child, obj = obj, name = name_of(obj) or "?" })
        child = try(function() return child:call("get_Next") end)
        guard = guard + 1
    end
    return out
end

-- 全量关节表（只用于诊断输出）
local function joint_map(tf)
    local map = {}
    local js = try(function() return tf:call("get_Joints") end)
    if js then
        local elems = try(function() return js:get_elements() end) or {}
        for _, j in ipairs(elems) do
            local n = try(function() return j:get_Name() end)
            if n and map[n] == nil then map[n] = j end
        end
    end
    return map
end

-- ★ 方法对象缓存（借鉴差分管理器 ArmorVariantManager 的 method_cache）：
--   每次 obj:call("名字") 都要按名字解析方法，热路径里非常贵；缓存 REMethodDefinition 后直接 :call。
local M_getJointByName, M_joint_get_pos, M_joint_set_pos, M_joint_get_base = nil, nil, nil, nil
do
    local jtd = get_type("via.Joint")
    if jtd ~= nil then
        M_joint_get_pos  = try(function() return jtd:get_method("get_LocalPosition") end)
        M_joint_set_pos  = try(function() return jtd:get_method("set_LocalPosition") end)
        M_joint_get_base = try(function() return jtd:get_method("get_BaseLocalPosition") end)
    end
end
do
    local td = get_type("via.Transform")
    if td ~= nil then M_getJointByName = try(function() return td:get_method("getJointByName") end) end
    if M_getJointByName == nil then
        log.info("[" .. MOD_NAME .. "] 注意: via.Transform:getJointByName 方法缓存失败，回退为按名字调用")
    end
end

local function j_get_pos(j)
    if M_joint_get_pos ~= nil then
        local ok, p = pcall(M_joint_get_pos.call, M_joint_get_pos, j)
        if ok then return p end
    end
    return try(function() return j:call("get_LocalPosition") end)
end
local function j_set_pos(j, v)
    if M_joint_set_pos ~= nil then
        local ok, r = pcall(M_joint_set_pos.call, M_joint_set_pos, j, v)
        if ok then return true end
    end
    return try(function() j:call("set_LocalPosition", v); return true end) == true
end
local function j_get_base(j)
    if M_joint_get_base ~= nil then
        local ok, p = pcall(M_joint_get_base.call, M_joint_get_base, j)
        if ok then return p end
    end
    return try(function() return j:call("get_BaseLocalPosition") end)
end

-- 取关节：优先用缓存的方法对象
local function joint_by_name(tf, jn)
    if M_getJointByName ~= nil then
        local ok, j = pcall(M_getJointByName.call, M_getJointByName, tf, jn)
        if ok and j ~= nil then return j end
    end
    return try(function() return tf:call("getJointByName", jn) end)
end

-- ★ 廉价探测（对应差分管理器的"增量/分批扫描"）：先用 5 根代表骨判断这个部件像不像"自带脸"，
--   命中才补全其余关节。实测大多数部件（helm/body/arm/leg）一根脸骨都没有，
--   每个部件的引擎调用从 54 次降到约 5 次（约 10 倍）。
local PROBE_JOINTS = { "Jaw_00", "Head_00", "L_Up_Eyelib", "Make_Mouth", "Brow" }
local function lookup_face_joints(tf)
    local out, got = {}, 0
    for _, jn in ipairs(PROBE_JOINTS) do
        local j = joint_by_name(tf, jn)
        if j ~= nil then out[jn] = j; got = got + 1 end
    end
    state.st.probe_n = (state.st.probe_n or 0) + 1
    if got < 2 then return nil, 0 end        -- 探针没命中 → 这个部件没有自带脸，立刻返回
    for _, jn in ipairs(FACE_JOINTS) do
        if out[jn] == nil then
            local j = joint_by_name(tf, jn)
            if j ~= nil then out[jn] = j; got = got + 1 end
        end
    end
    if got < 3 then return nil, 0 end
    return out, got
end

local function face_hits_from_map(m)
    local hits, present = 0, {}
    for _, n in ipairs(FACE_JOINTS) do
        if m[n] then hits = hits + 1; table.insert(present, n) end
    end
    return hits, present
end

local function name_has_non_face_kw(name)
    for _, k in ipairs(NON_FACE_KEYWORDS) do
        if string.find(name, k) then return true end
    end
    return false
end

local function find_child_exact(tf, name)
    for _, c in ipairs(iter_children(tf)) do
        if c.name == name then return c end
    end
    return nil
end

local function v_copy(p) return { x = p.x, y = p.y, z = p.z } end
local function v_new(x, y, z) return try(function() return Vector3f.new(x, y, z) end) end
local function q_copy(q) return { x = q.x, y = q.y, z = q.z, w = q.w } end
local function q_isnan(q) return (q.x ~= q.x) or (q.y ~= q.y) or (q.z ~= q.z) or (q.w ~= q.w) end

local function q_mul(a, b)
    return {
        x = a.w*b.x + a.x*b.w + a.y*b.z - a.z*b.y,
        y = a.w*b.y - a.x*b.z + a.y*b.w + a.z*b.x,
        z = a.w*b.z + a.x*b.y - a.y*b.x + a.z*b.w,
        w = a.w*b.w - a.x*b.x - a.y*b.y - a.z*b.z,
    }
end
local function q_conj(q) return { x = -q.x, y = -q.y, z = -q.z, w = q.w } end
local function q_norm(q)
    local n = math.sqrt(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w)
    if n == 0 then return { x = 0, y = 0, z = 0, w = 1 } end
    return { x = q.x/n, y = q.y/n, z = q.z/n, w = q.w/n }
end
local function q_scale_angle(q, k)
    q = q_norm(q)
    local w = q.w
    if w > 1 then w = 1 elseif w < -1 then w = -1 end
    local ang = 2 * math.acos(w)
    local s = math.sqrt(1 - w*w)
    if s < 1e-6 or ang < 1e-6 then return { x = 0, y = 0, z = 0, w = 1 } end
    local ax, ay, az = q.x/s, q.y/s, q.z/s
    local half = ang * k * 0.5
    local sh = math.sin(half)
    return { x = ax*sh, y = ay*sh, z = az*sh, w = math.cos(half) }
end

local function scale_for(jn)
    local g = GROUP_OF[jn]
    if g == "eyelid" then return state.scale_blink end
    if g == "brow"   then return state.scale_brow end
    return state.scale_expr
end

-- ============================== 角色收集 ==============================
local function get_current_scene()
    local sm = sdk.get_native_singleton("via.SceneManager")
    if sm == nil then return nil end
    local td = get_type("via.SceneManager")
    if td == nil then return nil end
    return try(function() return sdk.call_native_func(sm, td, "get_CurrentScene") end)
end

-- 场景扫描（较贵）：找所有名为 face_base 的 Transform
local last_scene_scan = -9999
local function scan_face_base_transforms()
    local t0 = now_ms()
    local out = {}
    local scene = get_current_scene()
    if scene == nil then return out end
    local scene_td = get_type("via.Scene")
    local tr_td = get_type("via.Transform")
    if scene_td == nil or tr_td == nil then return out end
    local m = try(function() return scene_td:get_method("findComponents(System.Type)") end)
    if m == nil then return out end
    local rt = try(function() return tr_td:get_runtime_type() end)
    local list = try(function() return m:call(scene, rt) end)
    if list == nil then return out end
    local elems = try(function() return list:get_elements() end) or list
    for _, tf in ipairs(elems) do
        local obj = obj_of(tf)
        if name_of(obj) == FACE_PART_NAME then table.insert(out, tf) end
    end
    record_phase(state.st, "scan_n", "scan_ms", "scan_max", t0)
    return out
end

local function collect_characters(with_scene)
    local res, seen = {}, {}

    local function add_into(tbl, seen_tbl, tf, tag, face_tf, kind)
        if tf == nil then return end
        local key = try(function() return tostring(tf) end)
        if key == nil then return end
        if seen_tbl[key] then
            if face_tf and tbl[key].face_tf == nil then tbl[key].face_tf = face_tf end
            return
        end
        seen_tbl[key] = true
        tbl[key] = { tf = tf, tag = tag, face_tf = face_tf, kind = kind or "scene" }
    end
    local function add(tf, tag, face_tf, kind) add_into(res, seen, tf, tag, face_tf, kind) end

    if with_scene then
        last_scene_scan = state.frame
        local sc, sc_seen = {}, {}
        for _, ftf in ipairs(scan_face_base_transforms()) do
            local parent = try(function() return ftf:call("get_Parent") end)
            if parent ~= nil then
                add_into(sc, sc_seen, parent, "场景", ftf, "scene")
            else
                add_into(sc, sc_seen, ftf, "场景(无父级)", ftf, "scene")
            end
        end
        state.scene_chars = sc
    end
    for _, v in pairs(state.scene_chars or {}) do add(v.tf, v.tag, v.face_tf) end

    -- ★ v1.0.3：联机队友识别（借鉴差分管理器用 getPlayerIndex() 区分本地/队友的做法）
    local pm = sdk.get_managed_singleton("snow.player.PlayerManager")
    if pm ~= nil then
        local master_idx = nil
        local mp = try(function() return pm:call("findMasterPlayer()") end)
                    or try(function() return pm:call("findMasterPlayer") end)
        if is_alive(mp) then
            master_idx = try(function() return mp:call("getPlayerIndex") end)
        end
        local pl = try(function() return pm:get_field("PlayerList") end)
        if pl ~= nil then
            for i, p in pairs(pl) do
                if is_alive(p) then
                    local obj = try(function() return p:call("get_GameObject") end)
                    local tf = is_alive(obj) and try(function() return obj:call("get_Transform") end) or nil
                    local tn = try(function() return p:get_type_definition():get_name() end) or "?"
                    local idx = try(function() return p:call("getPlayerIndex") end)
                    local is_remote = (type(idx) == "number") and (type(master_idx) == "number")
                                      and (idx ~= master_idx)
                    local is_preview = (type(tn) == "string")
                        and (string.find(tn, "Preview") ~= nil or string.find(tn, "SaveLoad") ~= nil
                             or string.find(tn, "Lobby") ~= nil)
                    if is_remote and not is_preview and state.enable_multiplayer == false then
                        state.st.remote_skip = (state.st.remote_skip or 0) + 1
                    elseif is_remote and not is_preview then
                        state.st.remote_n = (state.st.remote_n or 0) + 1
                        add(tf, "联机队友[" .. tostring(i) .. ":" .. tostring(tn) .. "]", nil, "remote")
                    else
                        local k = is_preview and "preview" or "local"
                        add(tf, "PlayerList[" .. tostring(i) .. ":" .. tostring(tn) .. "]", nil, k)
                    end
                end
            end
        end
    end

    local em = sdk.get_managed_singleton("snow.eventcut.EventManager")
    if em ~= nil then
        local stack = try(function() return em:call("get_LoadHandlerStack") end)
        if stack ~= nil then
            for i, handler in pairs(stack) do
                if is_alive(handler) then
                    local uem = try(function() return handler:call("findUniqueEventManager") end)
                    if is_alive(uem) then
                        local epl = try(function() return uem:call("get_EventPlayerList") end)
                        if epl ~= nil then
                            local arr = try(function() return epl:call("ToArray") end) or epl
                            for j, ep in pairs(arr) do
                                if is_alive(ep) then
                                    local obj = try(function() return ep:call("get_GameObject") end)
                                    local tf = is_alive(obj) and try(function() return obj:call("get_Transform") end) or nil
                                    add(tf, "过场[" .. tostring(i) .. ":" .. tostring(j) .. "]", nil, "event")
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return res
end

-- ============================== 单角色分析 ==============================
local function analyze_char(root_tf, face_tf)
    local t_prof = prof_begin()
    local ch = { tf = root_tf }

    local src_tf, src_name, src_hits = nil, "?", 0
    if face_tf ~= nil then
        local _, h = lookup_face_joints(face_tf)
        if h > 0 then src_tf, src_name, src_hits = face_tf, FACE_PART_NAME, h end
    end
    local fb = (src_tf == nil) and find_child_exact(root_tf, FACE_PART_NAME) or nil
    if src_tf == nil and fb and fb.tf then
        local _, h = lookup_face_joints(fb.tf)
        if h > 0 then src_tf, src_name, src_hits = fb.tf, FACE_PART_NAME, h end
    end
    if src_tf == nil then
        for _, c in ipairs(iter_children(root_tf)) do
            if c.tf then
                local _, h = lookup_face_joints(c.tf)
                if h > src_hits then src_tf, src_name, src_hits = c.tf, c.name, h end
            end
            if src_hits >= #FACE_JOINTS then break end
        end
    end
    ch.src_tf, ch.src_name, ch.src_hits = src_tf, tostring(src_name), src_hits

    local src_key = src_tf and tostring(src_tf) or ""
    local function pick_target_in(rt)
        local d, dh = nil, 0
        if state.target_match == "auto" then
            for _, c in ipairs(iter_children(rt)) do
                if c.tf and tostring(c.tf) ~= src_key and not name_has_non_face_kw(c.name) then
                    local _, h = lookup_face_joints(c.tf)
                    if h > dh then d, dh = c, h end
                    if dh >= #FACE_JOINTS then break end
                end
            end
        else
            for _, c in ipairs(iter_children(rt)) do
                if type(c.name) == "string" and tostring(c.tf) ~= src_key
                   and string.find(c.name, state.target_match) then
                    local _, h = lookup_face_joints(c.tf)
                    if h > dh then d, dh = c, h end
                end
            end
        end
        return d, dh
    end

    local dst, dst_hits = pick_target_in(root_tf)
    if dst == nil or dst_hits == 0 then
        local p = try(function() return root_tf:call("get_Parent") end)
        if p ~= nil then
            local d2, h2 = pick_target_in(p)
            if d2 ~= nil and h2 > (dst_hits or 0) then
                dst, dst_hits = d2, h2
                ch.root_up, ch.root_up_tf = true, p
            end
        end
    end
    ch.dst_tf, ch.dst_name, ch.dst_hits = (dst and dst.tf), (dst and dst.name), dst_hits
    ch.dst_obj = dst and dst.obj or nil
    ch.face_tf = face_tf or (fb and fb.tf) or nil
    ch.face_obj = ch.face_tf and obj_of(ch.face_tf) or nil
    ch.joints = nil                       -- 逐关节缓存，绑定时按需建立
    prof_finish("分析角色", t_prof)
    return ch
end

-- 角色结构诊断（自动写日志，便于定位过场/预览模型）
local function dump_char_structure(tag, ch, root_tf)
    local function parts_of(rt)
        local out = {}
        for _, c in ipairs(iter_children(rt)) do
            if #out >= 14 then break end
            local m = joint_map(c.tf)
            local cnt = 0
            for _ in pairs(m) do cnt = cnt + 1 end
            local hits = face_hits_from_map(m)
            table.insert(out, string.format("%s(%d骨/%d脸骨)", tostring(c.name), cnt, hits))
        end
        return table.concat(out, " ")
    end
    local rn, robj = "?", obj_of(root_tf)
    if robj ~= nil then rn = name_of(robj) or "?" end
    local up = ""
    if ch.root_up_tf ~= nil then
        local pn, pobj = "?", obj_of(ch.root_up_tf)
        if pobj ~= nil then pn = name_of(pobj) or "?" end
        up = string.format("  ||  上一级根=%s 子部件: %s", tostring(pn), parts_of(ch.root_up_tf))
    end
    note(string.format("结构[%s] 根=%s 源=%s(%d脸骨) 目标=%s(%d脸骨) 子部件: %s%s",
        tostring(tag), tostring(rn), tostring(ch.src_name), ch.src_hits or 0,
        tostring(ch.dst_name), ch.dst_hits or 0, parts_of(root_tf), up))
end

-- 材质级隐藏（绝不用 mesh set_Enabled：会让引擎回收部件 → 黑屏）
local function hide_part_materials(part_obj)
    if not is_alive(part_obj) then return false, 0, 0 end
    local mesh = get_comp(part_obj, "via.render.Mesh")
    if mesh == nil then return false, 0, 0 end
    local n = try(function() return mesh:call("get_MaterialNum") end)
    if type(n) ~= "number" or n <= 0 then return false, 0, 0 end
    local ok = 0
    for j = 0, n - 1 do
        if try(function() mesh:call("setMaterialsEnable", j, false); return true end) then ok = ok + 1 end
    end
    return ok > 0, ok, n
end

local function apply_hides_for(ch)
    if state.hide_face and ch.face_obj ~= nil then
        local k = "face:" .. tostring(ch.face_obj)
        if state.hide_keys[k] ~= true then
            local ok, cnt, total = hide_part_materials(ch.face_obj)
            if ok then
                state.hide_keys[k] = true
                note(string.format("已隐藏游戏原版脸（材质级 %d/%d）", cnt, total))
            end
        end
    end
    if state.hide_hair and ch.tf ~= nil then
        for _, c in ipairs(iter_children(ch.tf)) do
            if type(c.name) == "string" and string.find(c.name, "hair") then
                local k = "hair:" .. tostring(c.obj)
                if state.hide_keys[k] ~= true then
                    local ok, cnt, total = hide_part_materials(c.obj)
                    if ok then
                        state.hide_keys[k] = true
                        note(string.format("已隐藏头发 %s（材质级 %d/%d）", tostring(c.name), cnt, total))
                    end
                end
                break
            end
        end
    end
end

-- ============================== 角色刷新 ==============================
local function char_valid(ch)
    if ch == nil then return false end
    if ch.src_tf == nil or (ch.src_hits or 0) == 0 then return false end
    if ch.dst_tf == nil or (ch.dst_hits or 0) == 0 then return false end
    if ch.dst_tf == ch.src_tf then return false end
    return true
end

local function child_sig(tf)
    local t_prof = prof_begin()
    local names = {}
    for _, c in ipairs(iter_children(tf)) do
        names[#names + 1] = tostring(c.name)
        if #names >= 16 then break end
    end
    local out = table.concat(names, ",")
    prof_finish("子部件签名", t_prof)
    return out
end

local function refresh_characters(force_full)
    local t0 = now_ms()
    local valid = 0
    for _, ch in pairs(state.chars) do
        if char_valid(ch) then valid = valid + 1 end
    end
    -- ★ v1.0.4：场景扫描只在 载入 / 手动重扫 / 完全没有有效角色（约 9 秒兜底）时执行
    local need_scan = (force_full == true) or state.dirty
    if not need_scan and SCAN_INTERVAL > 0 then
        need_scan = (state.frame - last_scene_scan) >= SCAN_INTERVAL
    end
    if not need_scan and valid == 0 then
        need_scan = (state.frame - last_scene_scan) >= SCAN_INTERVAL_IDLE
    end
    local found = collect_characters(need_scan)

    -- 快速路径：key 集合未变 + 缓存有效 + 子部件未变 → 完全不重算
    if not state.dirty then
        local same, n = true, 0
        for k in pairs(found) do
            n = n + 1
            if state.chars[k] == nil then same = false; break end
        end
        if same then
            for k in pairs(state.chars) do
                if found[k] == nil then same = false; break end
            end
        end
        if same and n == state.char_count then
            local now_ttl = os.clock()
            for _, ch in pairs(state.chars) do
                -- ★ v1.0.5：无效角色在 miss_ttl 内不再推翻快速路径
                --   （联机队友必然长期无效；旧规则导致每轮刷新都全体重算 → 每 0.4 秒 5~6ms 尖峰）
                if not char_valid(ch) then
                    if (now_ttl - (ch.checked_at or 0)) < (state.miss_ttl or 3.0) then
                        -- 仍在有效期内：沿用旧结论
                    else
                        same = false
                        break
                    end
                end
                if ch.dst_obj ~= nil and not is_alive(ch.dst_obj) then same = false; break end
                if ch.face_obj ~= nil and not is_alive(ch.face_obj) then same = false; break end
                -- ★ v1.0.8：队友的部件签名每 SIG_REMOTE_EVERY 帧只查 1 个；本地/过场/预览照旧每轮
                local do_sig = true
                if ch.kind == "remote" then
                    do_sig = ((state.frame % SIG_REMOTE_EVERY) == 0)
                             and (state.sig_remote_key == nil or state.sig_remote_key == ch.key)
                end
                if do_sig and child_sig(ch.tf) ~= ch.sig then same = false; break end
            end
        end
        if same then
            for _, key in ipairs(state.char_order) do
                local ch = state.chars[key]
                if ch then apply_hides_for(ch) end
            end
            record_phase(state.st, "rf_n", "rf_ms", "rf_max", t0)
            return state.char_count
        end
    end

    local chars, order, descs = {}, {}, {}
    local canon_seen = {}
    local analyzed_n = 0          -- ★ v1.1.0 本轮已重新分析的个数（受 ANALYZE_BUDGET 限制）
    local n = 0
    for key, c in pairs(found) do
        n = n + 1
        if n > MAX_CHARS then break end
        -- ★ v1.0.6：这个角色的分析能不能直接复用？
        --   ① 无效角色（联机队友、模型没建好）在 miss_ttl 内直接沿用 —— 连签名都不算；
        --   ② 有效角色：部件签名没变 + 在 hit_ttl 内 → 沿用；
        --   ③ 复用即"重新确认过"，刷新 checked_at，否则 TTL 不前进会导致每 15 帧白扫一次。
        local prev = state.chars[key]
        local ch = nil
        local now_c = os.clock()
        if prev ~= nil then
            local age = now_c - (prev.checked_at or 0)
            if (not char_valid(prev)) and age < (state.miss_ttl or 3.0) then
                ch = prev
                ch.checked_at = now_c
                state.st.reuse_n = (state.st.reuse_n or 0) + 1
                state.st.reuse_fast_n = (state.st.reuse_fast_n or 0) + 1
            else
                -- ★ v1.0.8：队友只在自己轮到的帧才算签名，其余时刻沿用旧签名
                local sig_now = prev.sig
                if c.kind ~= "remote" or ((state.frame % SIG_REMOTE_EVERY) == 0) then
                    sig_now = child_sig(c.tf)
                end
                if prev.sig == sig_now and age < (state.hit_ttl or 10.0) then
                    ch = prev
                    ch.checked_at = now_c
                    state.st.reuse_n = (state.st.reuse_n or 0) + 1
                end
            end
        end
        if ch == nil then
            if prev ~= nil and analyzed_n >= ANALYZE_BUDGET then
                -- ★ v1.1.0 分帧预算：本轮预算用尽 → 先沿用旧分析，下一轮再补算
                ch = prev
                state.st.defer_n = (state.st.defer_n or 0) + 1
            else
                analyzed_n = analyzed_n + 1
                ch = analyze_char(c.tf, c.face_tf)
                ch.key, ch.tag = key, c.tag
                ch.sig = child_sig(c.tf)   -- ★ 修 v1.0.8 的 sig 作用域 bug（原来写成了 nil）
                ch.dst_key = ch.dst_tf and tostring(ch.dst_tf) or nil
                ch.checked_at = os.clock()
                if not char_valid(ch) then state.st.invalid_n = (state.st.invalid_n or 0) + 1 end
                state.st.analyze_n = (state.st.analyze_n or 0) + 1
            end
        end
        ch.kind = c.kind or ch.kind or "scene"
        ch.canon = ch.src_tf and tostring(ch.src_tf) or nil
        -- ★ v1.0.8 按源对象身份去重：同一角色被 场景/队友/PlayerList 重复收录时合并
        local dup = ch.canon and canon_seen[ch.canon]
        if dup ~= nil then
            state.st.dup_n = (state.st.dup_n or 0) + 1
            local r_new, r_old = KIND_RANK[ch.kind] or 0, KIND_RANK[dup.kind] or 0
            if r_new > r_old then
                chars[dup.key] = nil
                for di = #order, 1, -1 do if order[di] == dup.key then table.remove(order, di) end end
                canon_seen[ch.canon] = ch
                chars[key] = ch
                table.insert(order, key)
            end
        else
            if ch.canon then canon_seen[ch.canon] = ch end
            chars[key] = ch
            table.insert(order, key)
        end
        apply_hides_for(ch)
        if state.debug_structure and state.dumped[key] ~= true and not char_valid(ch) then
            state.dumped[key] = true
            dump_char_structure(c.tag, ch, c.tf)
        end
        if ch.dst_tf ~= nil and ch.src_tf ~= nil then
            table.insert(descs, string.format("%s:%s→%s", tostring(c.tag), tostring(ch.src_name), tostring(ch.dst_name)))
        end
    end
    -- ★ 防抖动：本轮收集里没有"有效角色"时，先保留上一次映射一小段时间，不要立刻清空
    local new_valid = 0
    for _, ch in pairs(chars) do if char_valid(ch) then new_valid = new_valid + 1 end end
    if new_valid == 0 and valid > 0 and state.char_count > 0 then
        state.stale_frames = (state.stale_frames or 0) + 1
        if state.stale_frames <= STICKY_FRAMES then
            if state.stale_frames == 1 then
                note("角色暂时丢失 → 保留上一次映射最多 " .. STICKY_FRAMES .. " 帧（防抖动）")
            end
            state.dirty = false
            record_phase(state.st, "rf_n", "rf_ms", "rf_max", t0)
            return state.char_count
        end
    end
    state.stale_frames = 0

    local changed = (#order ~= #state.char_order)
    if not changed then
        for i = 1, #order do
            if order[i] ~= state.char_order[i] then changed = true; break end
        end
    end
    if changed then state.base_src_logged = false end
    state.chars, state.char_order, state.char_count = chars, order, #order
    state.dirty = false

    local dsig = table.concat(descs, "|")
    if changed or dsig ~= state.last_desc_sig then
        state.last_desc_sig = dsig
        note(string.format("角色 %d 个  %s", #order, table.concat(descs, "  |  ")))
    end
    record_phase(state.st, "rf_n", "rf_ms", "rf_max", t0)
    return #order
end

-- ============================== 位移增量映射（性能优化版） ==============================
local function base_of_pos(ch, e, jn, sval)
    local b = e.base
    if b == nil then
        local sb, db = j_get_base(e.sj), j_get_base(e.dj)
        b = {
            sx = sb and sb.x or sval.x, sy = sb and sb.y or sval.y, sz = sb and sb.z or sval.z,
            dx = db and db.x or sval.x, dy = db and db.y or sval.y, dz = db and db.z or sval.z,
        }
        e.base = b
        if state.base_src_logged ~= true then
            state.base_src_logged = true
            note("静止位来源: " .. ((sb ~= nil and db ~= nil) and "引擎 get_BaseLocalPosition" or "首帧快照"))
        end
    end
    return b
end

-- 一次性校验：Vector3f 复用（原地改值 + set_LocalPosition）是否真的生效
local function verify_vec_reuse(dj)
    if state.vec_mut_ok ~= nil then return state.vec_mut_ok end
    local p0 = try(function() return dj:call("get_LocalPosition") end)
    local v = p0 and v_new(p0.x, p0.y, p0.z)
    local ok = false
    if v ~= nil then
        v.x = p0.x + 0.001
        try(function() dj:call("set_LocalPosition", v); return true end)
        local p1 = try(function() return dj:call("get_LocalPosition") end)
        ok = (p1 ~= nil) and (math.abs((p1.x or 0) - (p0.x + 0.001)) < 1e-4)
        local rv = v_new(p0.x, p0.y, p0.z)
        if rv then try(function() dj:call("set_LocalPosition", rv); return true end) end
    end
    state.vec_mut_ok = ok
    note("Vector3f 复用: " .. (ok and "可用（每关节仅分配一次）" or "不可用（回退为每次新建）"))
    return ok
end

local function write_pos(e, nx, ny, nz)
    if state.vec_mut_ok == nil and e.dj ~= nil then verify_vec_reuse(e.dj) end
    if state.vec_mut_ok == true then
        if e.v == nil then e.v = v_new(nx, ny, nz) end
        if e.v ~= nil then
            e.v.x, e.v.y, e.v.z = nx, ny, nz
            return j_set_pos(e.dj, e.v)
        end
    end
    local v = v_new(nx, ny, nz)
    return v ~= nil and j_set_pos(e.dj, v)
end

local function pause_for(reason)
    state.pause_frames = PAUSE_ON_FAIL
    state.fail_streak = state.fail_streak + 1
    state.dirty = true
    if state.fail_streak <= 3 then
        note(reason .. " → 暂停 " .. PAUSE_ON_FAIL .. " 帧后重扫（连续 " .. state.fail_streak .. "）")
    end
    if state.fail_streak >= MAX_FAIL_STREAK then
        state.auto = false
        note("连续失败过多，已自动停止施加（自保）；在面板点『恢复施加』可重新开启")
    end
end

-- 单角色：只用缓存的关节对象 + 复用向量 + 变化才写（无 pcall，由调用方统一兜住）
local function bind_char(ch, force)
    local src_tf, dst_tf = ch.src_tf, ch.dst_tf
    if src_tf == nil or dst_tf == nil then return 0, 0 end

    ch.joints = ch.joints or {}
    local list = (state.joints == "all") and FACE_JOINTS or EXPR_JOINTS

    -- ★ v1.0.7 存活探测：源与目标各探一根骨，且全部 pcall 兜住
    --   （旧版只探目标、且没 pcall → 引擎对象一变就抛异常 → 置 dirty → 全员重扫风暴）
    local probe = ch.joints["Jaw_00"] or ch.joints["Head_00"] or ch.joints["Root"]
    if probe == nil or probe.dj == nil or probe.sj == nil then
        probe = {
            sj = joint_by_name(src_tf, "Jaw_00"),
            dj = joint_by_name(dst_tf, "Jaw_00"),
        }
    end
    if probe == nil or probe.dj == nil or probe.sj == nil then
        ch.ok, ch.fail = 0, 0
        return 0, 0, false
    end
    if j_get_pos(probe.dj) == nil or j_get_pos(probe.sj) == nil then
        ch.ok, ch.fail = 0, 0
        return 0, 0, false
    end

    local ok_cnt, wfail, missing, found = 0, 0, 0, 0
    local st = state.st
    -- ★ v1.1.0 方案A：本地/过场/预览 每 3 帧回看；队友 每 15 帧
    local quiet_every = (ch.kind == "remote") and QUIET_WRITE_EVERY or QUIET_EVERY_LOCAL
    for _, jn in ipairs(list) do
        local e = ch.joints[jn]
        if e == nil then
            e = {
                sj = try(function() return src_tf:call("getJointByName", jn) end),
                dj = try(function() return dst_tf:call("getJointByName", jn) end),
                lx = nil, ly = nil, lz = nil, v = nil,
            }
            ch.joints[jn] = e
        end
        -- ★ v1.1.0：安静关节按角色类别决定回看间隔（见 quiet_every）
        local skip_quiet = ((e.quiet or 0) > QUIET_TIMEOUT)
                           and ((state.frame % quiet_every) ~= 0)
        if skip_quiet then
            st.quiet_skip = (st.quiet_skip or 0) + 1
        else
        if e.sj == nil or e.dj == nil then
            missing = missing + 1
        else
            found = found + 1
            local ps = j_get_pos(e.sj)
            st.reads = st.reads + 1
            if ps ~= nil and not (ps.x ~= ps.x or ps.y ~= ps.y or ps.z ~= ps.z) then
                local b = base_of_pos(ch, e, jn, ps)
                local k = scale_for(jn)
                local nx = b.dx + (ps.x - b.sx) * k
                local ny = b.dy + (ps.y - b.sy) * k
                local nz = b.dz + (ps.z - b.sz) * k
                if jn == BLINK_BONE then
                    local dx, dy, dz = ps.x - b.sx, ps.y - b.sy, ps.z - b.sz
                    local mag = math.sqrt(dx*dx + dy*dy + dz*dz)
                    state.blink_now = mag
                    if mag > state.blink_max then state.blink_max = mag end
                    if state.frame % STAT_INTERVAL == 0 then state.blink_max = mag end
                    -- ★ v1.0.6 诊断：上一帧写出去的值有没有被引擎改掉（两方拉锯）
                    local dbg = state.dbg
                    if dbg.wrote ~= nil then
                        local pdst = e.dj:call("get_LocalPosition")
                        if pdst == nil
                           or math.abs((pdst.x or 0) - dbg.wrote.x) > 1e-5
                           or math.abs((pdst.y or 0) - dbg.wrote.y) > 1e-5
                           or math.abs((pdst.z or 0) - dbg.wrote.z) > 1e-5 then
                            dbg.overwrite = dbg.overwrite + 1
                        end
                    end
                    -- ★ 诊断：源位移本身是否在来回摆（反向次数 / 最大跳变）
                    if dbg.last_mag ~= nil then
                        local dm = mag - dbg.last_mag
                        if math.abs(dm) > WRITE_EPS then
                            if dbg.last_dir ~= nil and (dm * dbg.last_dir) < 0 then
                                dbg.rev = dbg.rev + 1
                            end
                            dbg.last_dir = dm
                            if math.abs(dm) > dbg.jump then dbg.jump = math.abs(dm) end
                        end
                    end
                    dbg.last_mag = mag
                end
                local changed = (e.lx == nil) or (math.abs(nx - e.lx) > WRITE_EPS)
                             or (math.abs(ny - e.ly) > WRITE_EPS) or (math.abs(nz - e.lz) > WRITE_EPS)
                -- ★ 安静度：值没变就累计，变了立刻清零
                -- ★ v1.0.9 安全跳过：本帧目标值没变时，先读一次目标当前值；
                --   若已经等于我们要写的值（渲染结果完全相同）→ 跳过写入（写比读贵：写会弄脏 Transform）
                local need_write = changed or force or e.lx == nil
                if not need_write then
                    local pd = j_get_pos(e.dj)
                    if pd ~= nil and (math.abs((pd.x or 0) - nx) <= 1e-5
                       and math.abs((pd.y or 0) - ny) <= 1e-5
                       and math.abs((pd.z or 0) - nz) <= 1e-5) then
                        need_write = false
                        e.agree = (e.agree or 0) + 1
                        st.safe_skip = (st.safe_skip or 0) + 1
                    else
                        need_write = true
                        e.agree = 0
                    end
                else
                    e.agree = 0
                end
                -- 长期"引擎值==我们值"的骨 → 交给安静关节机制（连读都省）
                e.quiet = e.agree or 0
                if need_write then
                    if write_pos(e, nx, ny, nz) then
                        e.lx, e.ly, e.lz = nx, ny, nz
                        st.writes = st.writes + 1
                        if jn == BLINK_BONE then
                            state.dbg.wrote = { x = nx, y = ny, z = nz }
                            state.dbg.wrote_frame = state.frame
                        end
                    else
                        wfail = wfail + 1
                    end
                else
                    st.skips = st.skips + 1
                end
                ok_cnt = ok_cnt + 1
            else
                wfail = wfail + 1
            end
        end
        end
        if wfail >= MAX_WRITE_FAIL then break end
    end

    -- 全部关节都取不到 → 说明模型还没建好，强制重扫
    if found == 0 and #list > 0 then
        ch.ok, ch.fail = 0, 0
        ch.joints = nil
        return 0, 0, false
    end

    ch.ok, ch.fail, ch.missing = ok_cnt, wfail, missing
    return ok_cnt, wfail
end

local last_bind_sig = nil
local function bind_all()
    local t0 = now_ms()
    local tot_ok, tot_fail, tot_list = 0, 0, 0
    local hard_fail = false
    local force = (state.frame % FORCE_WRITE_EVERY) == 0

    -- ★ v1.0.5 目标去重：同一个目标部件每帧只允许一个角色写
    --   （CG 里过场事件玩家与大厅玩家都指向 f_wst279 时，两边互相覆盖 → 眼睛抖动）
    local by_dst = {}
    for _, key in ipairs(state.char_order) do
        local ch = state.chars[key]
        if ch ~= nil and ch.dst_key ~= nil and ch.src_tf ~= nil and char_valid(ch) then
            local g = by_dst[ch.dst_key]
            if g == nil then g = {}; by_dst[ch.dst_key] = g end
            g[#g + 1] = ch
        end
    end
    local owners = {}
    for dk, g in pairs(by_dst) do
        local chosen = nil
        -- ① 迟滞：上次的归属者如果还在，继续由它写（避免两个来源轮流抢同一目标）
        local prev = state.dst_owner[dk]
        if prev ~= nil then
            for _, c in ipairs(g) do if c.key == prev then chosen = c; break end end
        end
        -- ② 首次归属：优先"目标在本角色自己的层级里"，其次过场事件玩家，其次源脸骨更多
        if chosen == nil then
            for _, c in ipairs(g) do
                if chosen == nil then
                    chosen = c
                else
                    local better = false
                    local c_up, o_up = (c.root_up == true), (chosen.root_up == true)
                    if o_up and not c_up then
                        better = true
                    elseif o_up == c_up then
                        local c_cut = string.find(tostring(c.tag), "过场") ~= nil
                        local o_cut = string.find(tostring(chosen.tag), "过场") ~= nil
                        if c_cut and not o_cut then better = true
                        elseif c_cut == o_cut and (c.src_hits or 0) > (chosen.src_hits or 0) then better = true end
                    end
                    if better then chosen = c end
                end
            end
            state.dst_owner[dk] = chosen.key
            if #g > 1 then
                local others = {}
                for _, c in ipairs(g) do if c ~= chosen then table.insert(others, tostring(c.tag)) end end
                local sig = tostring(chosen.tag) .. "<" .. table.concat(others, ",")
                if state.last_drop_sig ~= sig then
                    state.last_drop_sig = sig
                    note(string.format("目标去重: %s 被 %d 个角色指向 → 归属 %s（跳过 %s）",
                        tostring(chosen.dst_name), #g, tostring(chosen.tag), table.concat(others, ",")))
                end
            end
        end
        owners[dk] = chosen
    end
    for dk in pairs(state.dst_owner) do
        if by_dst[dk] == nil then state.dst_owner[dk] = nil end
    end

    for _, key in ipairs(state.char_order) do
        local ch = state.chars[key]
        if ch ~= nil and ch.dst_key ~= nil and owners[ch.dst_key] == ch then
            local ok, a, b, bad = pcall(bind_char, ch, force)
            if not ok then
                ch.joints = nil
                ch.ok, ch.fail = 0, 0
                state.dirty = true
                if (state.frame - state.last_fail_log) > 600 then
                    state.last_fail_log = state.frame
                    note("绑定异常(将重扫): " .. tostring(a))
                end
            else
                tot_ok = tot_ok + (a or 0)
                tot_fail = tot_fail + (b or 0)
                if bad then hard_fail = true end
            end
            tot_list = tot_list + ((state.joints == "all") and #FACE_JOINTS or #EXPR_JOINTS)
        end
    end
    record_phase(state.st, "bd_n", "bd_ms", "bd_max", t0)
    state.bind_ok, state.bind_total, state.write_fail = tot_ok, tot_list, tot_fail
    if hard_fail then pause_for("写入连续失败"); return false end
    state.fail_streak = 0

    local sig = string.format("%d|%d|%d|%.1f|%.1f|%.1f", state.char_count, tot_ok, tot_fail,
        state.scale_blink, state.scale_brow, state.scale_expr)
    if sig ~= last_bind_sig then
        last_bind_sig = sig
        if tot_ok > 0 then
            note(string.format("表情映射生效: 角色=%d  合计 %d 根  失败=%d  幅度(眨眼/眉/其它)=%.1f/%.1f/%.1f",
                state.char_count, tot_ok, tot_fail, state.scale_blink, state.scale_brow, state.scale_expr))
        elseif state.char_count > 0 then
            note(string.format("有角色(%d 个)但没有可映射的『装备自带脸』（目标部件 0 脸骨）", state.char_count))
        end
    end
    return tot_ok > 0
end

-- ============================== 诊断（不挂按钮） ==============================
local function dump_type_members(type_name, report)
    local td = get_type(type_name)
    if td == nil then report.types[type_name] = { found = false }; return end
    local entry = { found = true, methods = {}, fields = {} }
    local ms = try(function() return td:get_methods() end)
    if ms then
        local elems = try(function() return ms:get_elements() end) or {}
        for _, m in ipairs(elems) do
            local n = try(function() return m:get_name() end)
            if n and #entry.methods < 400 then table.insert(entry.methods, n) end
        end
    end
    local fs = try(function() return td:get_fields() end)
    if fs then
        local elems = try(function() return fs:get_elements() end) or {}
        for _, f in ipairs(elems) do
            local n = try(function() return f:get_name() end)
            if n and #entry.fields < 400 then table.insert(entry.fields, n) end
        end
    end
    report.types[type_name] = entry
end

local function build_report()
    local report = {
        time = try(function() return os.date("%Y-%m-%d %H:%M:%S") end) or "n/a",
        mod  = MOD_NAME .. " v" .. MOD_VERSION,
        state = {
            chars = state.char_count, target_match = state.target_match, joints = state.joints,
            scale_blink = state.scale_blink, scale_brow = state.scale_brow, scale_expr = state.scale_expr,
            vec_mut_ok = state.vec_mut_ok,
            st = state.st,
            bind_ok = state.bind_ok, bind_total = state.bind_total, write_fail = state.write_fail,
        },
        types = {}, log = log_ring, characters = {},
    }
    for _, key in ipairs(state.char_order) do
        local ch = state.chars[key]
        if ch then
            table.insert(report.characters, {
                tag = ch.tag, src = ch.src_name, src_hits = ch.src_hits,
                dst = ch.dst_name, dst_hits = ch.dst_hits, ok = ch.ok, fail = ch.fail,
            })
        end
    end
    for _, t in ipairs(CANDIDATE_TYPES) do dump_type_members(t, report) end
    local p, fb = write_conf(REPORT_PATH, report)
    if p then REPORT_PATH = p end
    if fb then note("注意: " .. DATA_DIR .. " 写不进，报告已改到 " .. tostring(REPORT_PATH)) end
    note("诊断报告已写出: reframework/data/" .. tostring(REPORT_PATH))
    return report
end

-- ============================== 配置 ==============================
local conf = {}
local function default_conf()
    return {
        config_version = CONFIG_VERSION,
        _note = "target_match: 'auto' 自动选脸骨最多的装备部件 | joints: expr(50) | all(54)",
        _note2 = "scale_* 幅度倍率，0.2 一档（默认 2.0/2.0/2.0）。hide_* 材质级隐藏。log_stats 每 5 秒打印一次开销统计。",
        target_match = "auto", joints = "expr",
        write_pos_delta = true, write_rotation = false,
        write_every_frame = true,
        scale_blink = 2.0, scale_brow = 2.0, scale_expr = 2.0,
        hide_face = false, hide_hair = false,
        rescan_interval = 120,
        debug_structure = false,
        log_stats = true,
        enable_multiplayer = true,
        miss_ttl = 3.0,
        hit_ttl = 10.0,
    }
end

local function apply_conf(c)
    conf = c
    if type(conf.target_match) == "string" and conf.target_match ~= "" then state.target_match = conf.target_match end
    if type(conf.joints) == "string" then state.joints = conf.joints end
    if type(conf.write_pos_delta) == "boolean" then state.write_pos_delta = conf.write_pos_delta end
    if type(conf.write_rotation) == "boolean" then state.write_rotation = conf.write_rotation end
    if type(conf.write_every_frame) == "boolean" then state.write_every_frame = conf.write_every_frame end
    if type(conf.scale_blink) == "number" then state.scale_blink = snap_scale(conf.scale_blink) end
    if type(conf.scale_brow) == "number" then state.scale_brow = snap_scale(conf.scale_brow) end
    if type(conf.scale_expr) == "number" then state.scale_expr = snap_scale(conf.scale_expr) end
    if type(conf.hide_face) == "boolean" then state.hide_face = conf.hide_face end
    if type(conf.hide_hair) == "boolean" then state.hide_hair = conf.hide_hair end
    if type(conf.rescan_interval) == "number" then state.rescan_interval = conf.rescan_interval end
    if type(conf.debug_structure) == "boolean" then state.debug_structure = conf.debug_structure end
    if type(conf.log_stats) == "boolean" then state.log_stats = conf.log_stats end
    if type(conf.enable_multiplayer) == "boolean" then state.enable_multiplayer = conf.enable_multiplayer end
    if type(conf.miss_ttl) == "number" and conf.miss_ttl >= 0.1 then state.miss_ttl = conf.miss_ttl end
    if type(conf.hit_ttl) == "number" and conf.hit_ttl >= 0.1 then state.hit_ttl = conf.hit_ttl end
    state.dirty = true
end

local function load_conf()
    local c = json.load_file(CONFIG_PATH)
    if c == nil then
        c = default_conf()
        local p, fb = write_conf(CONFIG_PATH, c)
        if p then CONFIG_PATH = p end
        if fb then note("注意: " .. DATA_DIR .. " 写不进，配置已改到 " .. tostring(CONFIG_PATH)) end
        note("已生成默认配置 " .. tostring(CONFIG_PATH))
    elseif c.config_version ~= CONFIG_VERSION then
        c.rescan_interval = nil
        local pb = write_conf(BACKUP_PATH, c); if pb then BACKUP_PATH = pb end
        local d = default_conf()
        for k, v in pairs(c) do
            if k ~= "config_version" and k ~= "rescan_interval" and type(v) ~= "table" then d[k] = v end
        end
        c = d
        local p, fb = write_conf(CONFIG_PATH, c)
        if p then CONFIG_PATH = p end
        if fb then note("注意: " .. DATA_DIR .. " 写不进，配置已改到 " .. tostring(CONFIG_PATH)) end
        note("配置已升级到 v" .. CONFIG_VERSION .. "（旧配置备份为 " .. BACKUP_PATH .. "，幅度等设置保留）")
    end
    apply_conf(c)
end

local function save_conf()
    conf.config_version = CONFIG_VERSION
    conf.target_match, conf.joints = state.target_match, state.joints
    conf.write_pos_delta, conf.write_rotation = state.write_pos_delta, state.write_rotation
    conf.write_every_frame = state.write_every_frame
    conf.scale_blink, conf.scale_brow, conf.scale_expr = state.scale_blink, state.scale_brow, state.scale_expr
    conf.hide_face, conf.hide_hair = state.hide_face, state.hide_hair
    conf.rescan_interval = state.rescan_interval
    conf.debug_structure, conf.log_stats = state.debug_structure, state.log_stats
    conf.enable_multiplayer, conf.miss_ttl, conf.hit_ttl = state.enable_multiplayer, state.miss_ttl, state.hit_ttl
    local p, fb = write_conf(CONFIG_PATH, conf)
    if p then CONFIG_PATH = p end
    if fb then note("注意: " .. DATA_DIR .. " 写不进，配置已改到 " .. tostring(CONFIG_PATH)) end
    state.conf_dirty = false
end

-- ============================== 主循环 ==============================
local function tick()
    local t_tick = prof_begin()
    if not state.enable then return end
    if state.pause_frames > 0 then
        state.pause_frames = state.pause_frames - 1
        return
    end
    state.frame = state.frame + 1
    state.st.frames = state.st.frames + 1

    -- ★ v1.0.8：队友签名轮询 —— 每 SIG_REMOTE_EVERY 帧只挑 1 个队友去查部件签名
    if (state.frame % SIG_REMOTE_EVERY) == 0 then
        local n_remote, picked = 0, nil
        for _, k in ipairs(state.char_order) do
            local c = state.chars[k]
            if c ~= nil and c.kind == "remote" then
                n_remote = n_remote + 1
                if n_remote == (state.sig_remote_i or 1) then picked = k end
            end
        end
        if n_remote == 0 then
            state.sig_remote_key = nil
            state.sig_remote_i = 1
        else
            state.sig_remote_key = picked or state.char_order[1]
            state.sig_remote_i = ((state.sig_remote_i or 1) % n_remote) + 1
        end
    end

    -- ★ v1.0.3：无效角色只按 miss_ttl 重试（原来是每 15 帧 = 0.1 秒一次，联机时等于持续尖峰）
    local need_fast_retry = false
    local now_c = os.clock()
    for _, ch in pairs(state.chars) do
        if not char_valid(ch) then
            if (now_c - (ch.checked_at or 0)) >= (state.miss_ttl or 3.0) then
                need_fast_retry = true
                break
            end
        end
    end
    if state.dirty or (state.rescan_interval > 0 and (state.frame % state.rescan_interval) == 0)
       or (need_fast_retry and (state.frame % 15) == 0) then
        refresh_characters(false)
    end
    if state.auto then bind_all() end

    if state.conf_dirty and (state.frame % 120) == 0 then save_conf() end

    if state.log_stats and (state.frame % STAT_INTERVAL) == 0 then
        local st, f = state.st, math.max(state.st.frames, 1)
        note(string.format(
            "开销统计: 角色=%d  读/帧=%.1f  写/帧=%.1f  跳过/帧=%.1f  " ..
            "重扫=%d次(最多%.1fms)  扫描=%d次(最多%.1fms)  绑定=%.2fms/帧  Vector3f复用=%s  写模式=%s",
            state.char_count, st.reads / f, st.writes / f, st.skips / f,
            st.rf_n or 0, st.rf_max or 0, st.scan_n or 0, st.scan_max or 0,
            (st.bd_ms or 0) / f,
            state.vec_mut_ok == true and "是" or (state.vec_mut_ok == false and "否" or "未测"),
            state.write_every_frame and "每帧" or "变化时"))
        note(string.format("角色体检: 无效=%d次  联机队友=%d  队友已跳过=%d  探针部件=%d  安静关节跳过/帧=%.1f  分析=%d次  复用=%d次",
            st.invalid_n or 0, st.remote_n or 0, st.remote_skip or 0, st.probe_n or 0,
            (st.quiet_skip or 0) / f, st.analyze_n or 0, st.reuse_n or 0))
        note(string.format("    安全跳过(值已相同)=%.1f/帧  分帧预算延后分析=%d次",
            (st.safe_skip or 0) / f, st.defer_n or 0))
        note(string.format("    其中 直接沿用(无效角色/免签名)=%d次  源对象去重合并=%d次",
            st.reuse_fast_n or 0, st.dup_n or 0))
        prof_report()
        prof_reset()
        note(string.format("眨眼诊断: 反向=%d次  被引擎改写=%d次  最大跳变=%.5f  当前位移=%.5f",
            state.dbg.rev, state.dbg.overwrite, state.dbg.jump, state.blink_now))
        state.dbg = { rev = 0, overwrite = 0, jump = 0, last_mag = nil, last_dir = nil, wrote = nil, wrote_frame = -1 }
        state.st = { reads = 0, writes = 0, skips = 0, frames = 0 }
    end
    Prof.frames = Prof.frames + 1
    prof_finish("主循环(本帧)", t_tick)
end

-- ============================== 入口注册 ==============================
local function choose_entry()
    if (state.entry_count[ENTRY_PRIMARY] or 0) > 0 then state.entry_chosen = ENTRY_PRIMARY; return end
    for _, n in ipairs(ENTRY_FALLBACKS) do
        if (state.entry_count[n] or 0) > 0 then state.entry_chosen = n; return end
    end
end

local function on_entry(name)
    state.entry_count[name] = (state.entry_count[name] or 0) + 1
    if state.frame % 120 == 0 then choose_entry() end
    if name ~= state.entry_chosen then return end
    local ok, err = pcall(tick)
    if not ok and (state.frame - state.last_fail_log) > 600 then
        state.last_fail_log = state.frame
        note("主循环异常: " .. tostring(err))
    end
end

do
    local all = { ENTRY_PRIMARY }
    for _, n in ipairs(ENTRY_FALLBACKS) do table.insert(all, n) end
    for _, n in ipairs(all) do
        pcall(function() re.on_application_entry(n, function() on_entry(n) end) end)
    end
end

-- ============================== UI ==============================
local function slider(label, val, on_change)
    val = snap_scale(val)
    if state.slider_ok == nil then
        state.slider_ok = (type(imgui.slider_float) == "function")
        if not state.slider_ok then note("本版 imgui 无 slider_float，幅度调节退化为 +/- 按钮（每次 0.2）") end
    end
    local id = label .. "##" .. label
    if state.slider_ok then
        if state.slider_fmt_ok == nil then
            state.slider_fmt_ok = pcall(imgui.slider_float, id, val, 0.0, SCALE_MAX, "%.1f")
        end
        if state.slider_fmt_ok then
            local ch, v = imgui.slider_float(id, val, 0.0, SCALE_MAX, "%.1f")
            if ch and v then on_change(snap_scale(v)) end
        else
            local ch, v = imgui.slider_float(id, val, 0.0, SCALE_MAX)
            if ch and v then on_change(snap_scale(v)) end
        end
        return
    end
    if imgui.button("-##" .. label) then on_change(snap_scale(val - SCALE_STEP)) end
    imgui.same_line()
    if imgui.button("+##" .. label) then on_change(snap_scale(val + SCALE_STEP)) end
    imgui.same_line()
    imgui.text(string.format("%s = %.1f", label, val))
end

re.on_draw_ui(function()
    if not imgui.tree_node("LUA Face System  v" .. MOD_VERSION) then return end

    local _, en = imgui.checkbox("启用", state.enable); state.enable = en
    local _, mp_en = imgui.checkbox("联机队友(其他玩家)", state.enable_multiplayer)
    if mp_en ~= state.enable_multiplayer then
        state.enable_multiplayer = mp_en
        state.dirty = true
        state.conf_dirty = true
        note(mp_en and "已开启：处理联机队友" or "已关闭：不再处理联机队友")
    end

    if not state.auto then
        imgui.text("已因连续失败自动停止")
        imgui.same_line()
        if imgui.button("恢复施加") then
            state.auto = true
            state.fail_streak = 0
            state.dirty = true
            note("已恢复施加")
        end
    end

    if imgui.tree_node("眨眼/表情幅度") then
        slider("眨眼幅度(6根眼睑骨)", state.scale_blink, function(v)
            state.scale_blink = v; state.conf_dirty = true
        end)
        slider("眉毛幅度(5根)", state.scale_brow, function(v)
            state.scale_brow = v; state.conf_dirty = true
        end)
        slider("其它表情幅度(嘴/颊/下颚)", state.scale_expr, function(v)
            state.scale_expr = v; state.conf_dirty = true
        end)
        imgui.text(string.format("当前眨眼位移: 源=%.5f  峰值=%.5f  →  写入 = %.5f",
            state.blink_now, state.blink_max, state.blink_now * state.scale_blink))
        imgui.tree_pop()
    end

    if imgui.tree_node("部件与状态") then
        imgui.text("角色 = " .. state.char_count .. " 个（普通 / 存档预览 / 过场）")
        imgui.text("映射 = " .. state.bind_ok .. "/" .. state.bind_total .. "   失败 = " .. state.write_fail)
        if state.pause_frames > 0 or state.fail_streak > 0 then
            imgui.text("暂停中 = " .. state.pause_frames .. "   连续失败 = " .. state.fail_streak)
        end
        for i, key in ipairs(state.char_order) do
            if i > 3 then break end
            local ch = state.chars[key]
            if ch then
                imgui.text(string.format("  %s: %s → %s", tostring(ch.tag), tostring(ch.src_name), tostring(ch.dst_name)))
            end
        end

        local _, hf = imgui.checkbox("隐藏游戏原版脸(材质级)", state.hide_face)
        if hf ~= state.hide_face then
            state.hide_face = hf; state.hide_keys = {}; state.dirty = true; state.conf_dirty = true
        end
        imgui.same_line()
        local _, hh = imgui.checkbox("隐藏头发(材质级)", state.hide_hair)
        if hh ~= state.hide_hair then
            state.hide_hair = hh; state.hide_keys = {}; state.dirty = true; state.conf_dirty = true
        end

        if imgui.button("重新扫描") then state.dirty = true end
        imgui.same_line()
        if imgui.button("重新记录静止位") then
            for _, ch in pairs(state.chars) do
                if ch.joints then
                    for _, e in pairs(ch.joints) do e.base, e.lx, e.ly, e.lz = nil, nil, nil, nil end
                end
            end
            state.base_src_logged = false
            state.blink_max = 0
            note("静止位快照已清空（角色静止、脸上无表情时点效果最好）")
        end
        imgui.same_line()
        if imgui.button("保存配置") then save_conf(); note("配置已保存") end
        imgui.same_line()
        if imgui.button("读取配置") then
            load_conf()
            note(string.format("配置已读取：眨眼=%.1f 眉=%.1f 其它=%.1f",
                state.scale_blink, state.scale_brow, state.scale_expr))
        end

        imgui.text("配置: " .. CONFIG_PATH)
        imgui.tree_pop()
    end

    imgui.tree_pop()
end)

-- 载入阶段的每一步都单独兜住：任何异常都写进日志，绝不静默失败
local okc, errc = pcall(load_conf)
if not okc then note("配置载入失败: " .. tostring(errc)) end
local oke, erre = pcall(choose_entry)
if not oke then note("入口选择失败: " .. tostring(erre)) end
local okr, errr = pcall(refresh_characters, true)
if not okr then note("首帧扫描失败: " .. tostring(errr)) end
note(string.format("LUA Face System v%s 载入完成。幅度 眨眼=%.1f 眉=%.1f 其它=%.1f；当前角色=%d",
    MOD_VERSION, state.scale_blink, state.scale_brow, state.scale_expr, state.char_count))
