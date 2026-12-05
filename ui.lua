-- ~/.config/conky/ui.lua
-- Tabs: SYS / NET / DISK / PROC
-- Interaction: click a tab, or scroll the mouse wheel anywhere on the widget.
-- Scriptable too:  echo 3 > /tmp/conky_tab   (1=SYS 2=NET 3=DISK 4=PROC)

-- ── tweakables ──────────────────────────────────────────────────────────────
local STATE  = '/tmp/conky_tab'
local TABS   = { 'SYS', 'NET', 'DISK', 'PROC' }
local MARGIN = 12      -- must match border_inner_margin
local TAB_W  = 70      -- clickable width of each tab (px)
local TAB_H  = 38      -- clickable height of the tab bar (px, from window top)
local ACC    = '5ec8e5'
local ACC2   = '24505f'
local FULL   = 296     -- text width: minimum_width - 2*MARGIN
local MAX_FS = 5       -- max mounted filesystems shown

-- ── helpers ─────────────────────────────────────────────────────────────────
local hover = 0

local function slurp(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local s = f:read('*a')
  f:close()
  return s
end

local function get_tab()
  local n = tonumber(slurp(STATE) or '')
  if n and n >= 1 and n <= #TABS then return math.floor(n) end
  return 1
end

local function set_tab(n)
  n = ((n - 1) % #TABS) + 1
  local f = io.open(STATE, 'w')
  if f then f:write(tostring(n)); f:close() end
end

local function row(label, bar, value)
  return '${color2}' .. label .. '${color}${goto 52}' .. bar .. '${alignr}' .. value .. '\n'
end

local function kv(label, value)
  return '${color2}' .. label .. '${color}${alignr}' .. value .. '\n'
end

local function num_cores()
  local s, n = slurp('/proc/cpuinfo') or '', 0
  for _ in s:gmatch('processor%s*:') do n = n + 1 end
  return math.max(n, 1)
end

local function cpu_temp()
  local t = tonumber(slurp('/sys/class/thermal/thermal_zone0/temp') or '')
  return t and string.format('%d°C', t / 1000) or 'n/a'
end

local function default_iface()
  local f = io.open('/proc/net/route', 'r')
  if not f then return nil end
  for l in f:lines() do
    local name, dest = l:match('^(%S+)%s+(%x+)')
    if dest == '00000000' then f:close(); return name end
  end
  f:close()
  return nil
end

local function mounts()
  local ok = { ext4=1, ext3=1, btrfs=1, xfs=1, f2fs=1, vfat=1, ntfs=1, ntfs3=1, exfat=1, zfs=1 }
  local out, seen = {}, {}
  local f = io.open('/proc/mounts', 'r')
  if not f then return out end
  for l in f:lines() do
    local _, mp, fs = l:match('^(%S+)%s+(%S+)%s+(%S+)')
    if mp and ok[fs] and not seen[mp] and not mp:find('\\', 1, true)
       and not mp:find('^/boot') and not mp:find('^/snap') and not mp:find('^/var/lib') then
      seen[mp] = true
      out[#out + 1] = mp
      if #out >= MAX_FS then break end
    end
  end
  f:close()
  return out
end

-- ── mouse ───────────────────────────────────────────────────────────────────
function conky_on_mouse(ev)
  local t = ev.type
  if t == 'mouse_leave' then
    hover = 0
    return true
  elseif t == 'mouse_move' or t == 'button_down' then
    local idx = 0
    if ev.y < TAB_H and ev.x >= MARGIN then
      idx = math.floor((ev.x - MARGIN) / TAB_W) + 1
      if idx > #TABS then idx = 0 end
    end
    hover = idx
    if t == 'button_down' and ev.button == 'left' and idx > 0 then set_tab(idx) end
    return true
  elseif t == 'mouse_scroll' then
    set_tab(get_tab() + (ev.direction == 'up' and -1 or 1))
    return true
  end
  return false
end

-- ── chrome ──────────────────────────────────────────────────────────────────
local function tabbar(cur)
  local s = ''
  for i, name in ipairs(TABS) do
    local pos = (i - 1) * TAB_W
    local col, label = '${color3}', name
    if i == cur then
      col, label = '${color1}${font DejaVu Sans Mono:bold:size=9}', '● ' .. name
    elseif i == hover then
      col = '${color}'
    end
    s = s .. '${goto ' .. pos .. '}' .. col .. label .. '${font}'
  end
  return s .. '\n${color3}${hr 1}\n'
end

local function header()
  return '${voffset 4}${color}${font DejaVu Sans Mono:size=20}${time %H:%M}${font}'
      .. '${alignr}${color2}${time %a %d %b}\n'
      .. '${color3}${hr 1}\n'
end

local function footer()
  return '${color3}${hr 1}\n${color3}${nodename} · ${kernel}${alignr}up ${uptime_short}'
end

-- ── views ───────────────────────────────────────────────────────────────────
local function view_sys()
  local n = num_cores()
  local s = row('CPU', '${cpubar cpu0 5,150}', '${cpu cpu0}%')
  s = s .. '${cpugraph cpu0 26,' .. FULL .. ' ' .. ACC .. ' ' .. ACC2 .. '}\n'
  for i = 1, math.min(n, 16), 2 do
    s = s .. '${color2}' .. i .. '${color}${goto 20}${cpubar cpu' .. i .. ' 4,100}'
    if i + 1 <= n then
      s = s .. '${color2}${goto 150}' .. (i + 1) .. '${color}${goto 170}${cpubar cpu' .. (i + 1) .. ' 4,100}'
    end
    s = s .. '\n'
  end
  s = s .. '${voffset 4}'
  s = s .. row('RAM',  '${membar 5,150}',  '${mem} / ${memmax}')
  s = s .. row('SWP',  '${swapbar 5,150}', '${swap} / ${swapmax}')
  s = s .. '${voffset 4}'
  s = s .. kv('load',  '${loadavg}')
  s = s .. kv('freq',  '${freq_g 1} GHz')
  s = s .. kv('temp',  cpu_temp())
  s = s .. kv('procs', '${running_processes} / ${processes}')
  if slurp('/sys/class/power_supply/BAT0/capacity') then
    s = s .. row('BAT', '${battery_bar 5,150 BAT0}', '${battery_percent BAT0}% ${battery_time BAT0}')
  end
  return s
end

local function view_net()
  local ifc = default_iface()
  if not ifc then return '${color2}offline — no default route\n' end
  local s = kv('iface', ifc)
  s = s .. kv('ip', '${addr ' .. ifc .. '}')
  if slurp('/sys/class/net/' .. ifc .. '/wireless/status') then
    s = s .. kv('wifi', '${wireless_essid ' .. ifc .. '} ${wireless_link_qual_perc ' .. ifc .. '}%')
  end
  s = s .. '${voffset 4}'
  s = s .. '${color2}↓ ${color}${downspeed ' .. ifc .. '}${goto 156}${color2}↑ ${color}${upspeed ' .. ifc .. '}\n'
  s = s .. '${downspeedgraph ' .. ifc .. ' 34,140 ' .. ACC .. ' ' .. ACC2 .. '}'
        .. '${goto 156}${upspeedgraph ' .. ifc .. ' 34,140 ' .. ACC .. ' ' .. ACC2 .. '}\n'
  s = s .. '${voffset 4}'
  s = s .. kv('total ↓', '${totaldown ' .. ifc .. '}')
  s = s .. kv('total ↑', '${totalup ' .. ifc .. '}')
  s = s .. kv('tcp conns', '${tcp_portmon 1 65535 count}')
  return s
end

local function view_disk()
  local s = ''
  for _, mp in ipairs(mounts()) do
    local label = (mp == '/') and 'root' or (mp:match('[^/]+$') or mp)
    label = label:sub(1, 7)
    s = s .. '${color2}' .. label .. '${color}${goto 62}${fs_bar 5,110 ' .. mp .. '}'
          .. '${alignr}${fs_used ' .. mp .. '} / ${fs_size ' .. mp .. '}\n'
  end
  s = s .. '${voffset 6}'
  s = s .. '${color2}read ${color}${diskio_read}${goto 156}${color2}write ${color}${diskio_write}\n'
  s = s .. '${diskiograph_read 28,140 ' .. ACC .. ' ' .. ACC2 .. '}'
        .. '${goto 156}${diskiograph_write 28,140 ' .. ACC .. ' ' .. ACC2 .. '}\n'
  return s
end

local function view_proc()
  local s = '${color2}CPU${goto 150}%${alignr}pid\n'
  for i = 1, 5 do
    s = s .. '${color}${top name ' .. i .. '}${goto 150}${color1}${top cpu ' .. i .. '}${alignr}${color2}${top pid ' .. i .. '}\n'
  end
  s = s .. '${voffset 6}${color2}MEM${goto 150}%${alignr}res\n'
  for i = 1, 5 do
    s = s .. '${color}${top_mem name ' .. i .. '}${goto 150}${color1}${top_mem mem ' .. i .. '}${alignr}${color2}${top_mem mem_res ' .. i .. '}\n'
  end
  return s
end

local views = { view_sys, view_net, view_disk, view_proc }

-- ── entry point (called via ${lua_parse ui}) ────────────────────────────────
function conky_ui()
  local cur = get_tab()
  return tabbar(cur) .. header() .. views[cur]() .. footer()
end
