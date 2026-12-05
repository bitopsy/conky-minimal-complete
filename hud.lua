-- ~/.config/conky/hud.lua
-- Radar-HUD dashboard, vertical bar: clock, CPU radar, MEM/DISK rings, NETWORK
-- (rates, history, top remote hosts and ports), top processes (CPU | MEM) and a
-- read-only task list.
-- Display only and CLICK-THROUGH: the bar is drawn above other windows but ignores
-- the mouse, so you click/scroll the windows underneath (see clickthrough.py).
-- Tasks are read from ~/.config/conky/todo.txt ("[ ] text" / "[x] text", one per line).

require 'cairo'
pcall(require, 'cairo_xlib')

-- ── tweakables ──────────────────────────────────────────────────────────────
local BG_ALPHA = 0.06     -- panel fill (0 = none). Lower = more transparent
local FRAME_A  = 0.22     -- panel bracket/frame brightness
local SHADOW   = true     -- soft text shadow for legibility on bright wallpapers
local H12      = false    -- true = 12h clock
local CLICK_THROUGH = true -- mouse passes through the bar to windows below
local MAX_SPOKES = 32

local BASE_W = 320
local GAP    = 6
local PI, TAU = math.pi, 2 * math.pi

local ACC  = { 0.37, 0.78, 0.90 }   -- cyan
local VIO  = { 0.62, 0.55, 0.95 }   -- upload
local WARN = { 0.90, 0.63, 0.37 }
local CRIT = { 0.93, 0.35, 0.35 }
local DIM  = { 0.55, 0.60, 0.66 }
local TXT  = { 0.86, 0.88, 0.92 }

-- Panels stacked top to bottom over the full bar height.
-- Total height = sum(h) + 5 gaps = 992  (keep conky.conf minimum_height in sync).
local LAYOUT = {
  { 'clock', 112 }, { 'cpu', 262 }, { 'mem', 112 }, { 'net', 240 },
  { 'proc', 112 }, { 'todo', 124 },
}
local P = {}
do
  local y = 0
  for _, e in ipairs(LAYOUT) do
    P[e[1]] = { id = e[1], x = 0, y = y, w = BASE_W, h = e[2] }
    y = y + e[2] + GAP
  end
end

-- ── state ───────────────────────────────────────────────────────────────────
local cr, S = nil, 1
local frame, ready = 0, false
local shaped = false
local ncores = nil
local sm, hist = {}, {}
local nd_hist, nu_hist = {}, {}          -- network history (down / up, KiB/s)
local acc_d, acc_u, acc_n = 0, 0, 0       -- rate accumulator between slow refreshes
local d = { cpu = 0, core = {}, memp = 0, swapp = 0, fsp = 0, down = 0, up = 0,
            mem = '', memmax = '', swap = '', swapmax = '', fsu = '', fss = '',
            host = '', kernel = '', uptime = '', load = '', freq = '', temp = 0,
            iface = nil, ip = '', tdown = '', tup = '', top = {}, topm = {} }

-- ── utilities ───────────────────────────────────────────────────────────────
local function slurp(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local s = f:read('*a'); f:close()
  return s
end

local function trim(s) return (tostring(s):gsub('^%s+', ''):gsub('%s+$', '')) end
local function num(expr) return tonumber(trim(conky_parse(expr))) or 0 end
local function str(expr) return trim(conky_parse(expr)) end

local FPS_COMP = 4   -- update_interval is 4x slower than the 0.1s the easing was tuned for
local function ease(key, target, k)
  local v = sm[key] or target
  k = 1 - (1 - (k or 0.25)) ^ FPS_COMP
  v = v + (target - v) * k
  sm[key] = v
  return v
end

local function level(p)
  if p >= 90 then return CRIT elseif p >= 75 then return WARN end
  return ACC
end

local function fmt_rate(kib)
  if kib >= 1024 then return string.format('%.1fM', kib / 1024) end
  return string.format('%.0fK', kib)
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

local function count_cores()
  local s, n = slurp('/proc/cpuinfo') or '', 0
  for _ in s:gmatch('processor%s*:') do n = n + 1 end
  return math.max(n, 1)
end

local function clip(s, n)
  if utf8 and utf8.len(s) then
    if utf8.len(s) <= n then return s end
    return s:sub(1, utf8.offset(s, n) - 1) .. '…'
  end
  if #s <= n then return s end
  return s:sub(1, n - 1) .. '…'
end

local function clip_tail(s, n)   -- keep the END of long hostnames (the domain)
  if #s <= n then return s end
  return '…' .. s:sub(-(n - 1))
end

-- ── tasks (read-only) ───────────────────────────────────────────────────────
local TODO_FILE = (os.getenv('HOME') or '') .. '/.config/conky/todo.txt'
local VISIBLE = 5
local todos = {}

local function todo_load()
  local raw = slurp(TODO_FILE)
  local t = {}
  for raw_line in (raw or ''):gmatch('[^\r\n]+') do
    local l = trim(raw_line)
    if l ~= '' then
      local mark, rest = l:match('^%[([xX ])%]%s*(.*)$')
      if mark then t[#t + 1] = { text = rest, done = (mark ~= ' ') }
      else t[#t + 1] = { text = l, done = false } end
    end
  end
  -- open tasks first, finished ones after (stable within each group)
  local ordered = {}
  for _, it in ipairs(t) do if not it.done then ordered[#ordered + 1] = it end end
  for _, it in ipairs(t) do if it.done then ordered[#ordered + 1] = it end end
  todos = ordered
end

-- ── network connections (TCP, read from /proc/net/tcp and tcp6) ──────────────
-- Counts ESTABLISHED connections per remote IP and per service port. For a
-- connection to one of OUR listening ports the service port is the local one,
-- otherwise it is the remote one. Hostnames are resolved in the background
-- (getent hosts) and cached, so a slow DNS server can never stall the HUD.
local SERVICES = {
  [20]='ftp-data', [21]='ftp', [22]='ssh', [25]='smtp', [53]='dns', [80]='http', [110]='pop3',
  [123]='ntp', [143]='imap', [443]='https', [445]='smb', [465]='smtps', [587]='smtp',
  [853]='dot', [993]='imaps', [995]='pop3s', [1883]='mqtt', [3306]='mysql', [3389]='rdp',
  [5222]='xmpp', [5228]='gcm', [5432]='pgsql', [6379]='redis', [8080]='http-alt',
  [8443]='https-alt', [8883]='mqtts', [27017]='mongo',
}
local DNS_DIR = '/tmp/conky_hud_dns'
local dns, dns_started, dns_spawn = {}, {}, 0
local nconn, tophosts, topports = 0, {}, {}

local function hex_ip4(h)   -- 'AABBCCDD' as printed by /proc (little-endian)
  return string.format('%d.%d.%d.%d', tonumber(h:sub(7, 8), 16), tonumber(h:sub(5, 6), 16),
                                      tonumber(h:sub(3, 4), 16), tonumber(h:sub(1, 2), 16))
end

local function parse_ip6(h)  -- 32 hex chars = 4 little-endian 32-bit words
  local w = { h:sub(1, 8), h:sub(9, 16), h:sub(17, 24), h:sub(25, 32) }
  if w[1] == '00000000' and w[2] == '00000000' then
    if w[3] == 'FFFF0000' then return hex_ip4(w[4]) end                 -- IPv4-mapped
    if w[3] == '00000000' and w[4] == '01000000' then return nil end    -- ::1
  end
  local g = {}
  for i = 1, 4 do
    local x = w[i]
    g[#g + 1] = string.format('%x', tonumber(x:sub(7, 8) .. x:sub(5, 6), 16))
    g[#g + 1] = string.format('%x', tonumber(x:sub(3, 4) .. x:sub(1, 2), 16))
  end
  return table.concat(g, ':')
end

local function top_n(t, n)
  local a = {}
  for k, v in pairs(t) do a[#a + 1] = { key = k, n = v } end
  table.sort(a, function(x, y)
    if x.n ~= y.n then return x.n > y.n end
    return tostring(x.key) < tostring(y.key)
  end)
  local r = {}
  for i = 1, math.min(n, #a) do r[i] = a[i] end
  return r
end

local function scan_conns()
  local listening, est = {}, {}
  for _, file in ipairs({ '/proc/net/tcp', '/proc/net/tcp6' }) do
    local f = io.open(file, 'r')
    if f then
      f:read('*l')   -- header
      for l in f:lines() do
        local lport, rem, rport, st = l:match('^%s*%d+:%s+%x+:(%x+)%s+(%x+):(%x+)%s+(%x+)')
        if st == '0A' then
          listening[tonumber(lport, 16)] = true
        elseif st == '01' then
          local ip
          if #rem == 8 then
            ip = hex_ip4(rem)
            if ip:match('^127%.') then ip = nil end
          elseif #rem == 32 then
            ip = parse_ip6(rem)
          end
          if ip then est[#est + 1] = { ip, tonumber(lport, 16), tonumber(rport, 16) } end
        end
      end
      f:close()
    end
  end
  local hosts, ports = {}, {}
  for _, e in ipairs(est) do
    hosts[e[1]] = (hosts[e[1]] or 0) + 1
    local pt = listening[e[2]] and e[2] or e[3]
    ports[pt] = (ports[pt] or 0) + 1
  end
  nconn, tophosts, topports = #est, top_n(hosts, 4), top_n(ports, 4)
end

local function host_label(ip)
  local v = dns[ip]
  if v == nil then
    local raw = slurp(DNS_DIR .. '/' .. ip)
    if raw then
      v = trim(raw)
      if v == '' then v = false end
      dns[ip] = v
    elseif not dns_started[ip] and dns_spawn < 2 then
      dns_started[ip], dns_spawn = true, dns_spawn + 1
      os.execute(string.format(
        "mkdir -p '%s'; ( n=$(timeout 3 getent hosts %s | awk '{print $2; exit}'); " ..
        "echo \"$n\" > '%s/%s.tmp'; mv '%s/%s.tmp' '%s/%s' ) >/dev/null 2>&1 &",
        DNS_DIR, ip, DNS_DIR, ip, DNS_DIR, ip, DNS_DIR, ip))
    end
  end
  return v or ip
end

-- ── cairo helpers ───────────────────────────────────────────────────────────
local ext
local function col(c, a) cairo_set_source_rgba(cr, c[1], c[2], c[3], a or 1) end
local function lw(w) cairo_set_line_width(cr, w) end

local function arc(x, y, r, a0, a1)
  cairo_new_path(cr); cairo_arc(cr, x, y, r, a0, a1)
end

local function line(x1, y1, x2, y2)
  cairo_new_path(cr); cairo_move_to(cr, x1, y1); cairo_line_to(cr, x2, y2); cairo_stroke(cr)
end

local function rect_fill(x, y, w, h)
  cairo_new_path(cr); cairo_rectangle(cr, x, y, w, h); cairo_fill(cr)
end

local function text(s, x, y, size, c, a, align, bold)
  cairo_select_font_face(cr, 'DejaVu Sans Mono', CAIRO_FONT_SLANT_NORMAL,
    bold and CAIRO_FONT_WEIGHT_BOLD or CAIRO_FONT_WEIGHT_NORMAL)
  cairo_set_font_size(cr, size)
  if align == 'c' or align == 'r' then
    ext = ext or cairo_text_extents_t:create()
    cairo_text_extents(cr, s, ext)
    x = (align == 'c') and (x - ext.x_advance / 2) or (x - ext.x_advance)
  end
  if SHADOW then
    cairo_set_source_rgba(cr, 0, 0, 0, 0.55 * (a or 1))
    cairo_move_to(cr, x + 1, y + 1); cairo_show_text(cr, s)
  end
  col(c or TXT, a or 1)
  cairo_move_to(cr, x, y); cairo_show_text(cr, s)
end

local function brackets(x, y, w, h, L)
  cairo_new_path(cr)
  cairo_move_to(cr, x, y + L);         cairo_line_to(cr, x, y);         cairo_line_to(cr, x + L, y)
  cairo_move_to(cr, x + w - L, y);     cairo_line_to(cr, x + w, y);     cairo_line_to(cr, x + w, y + L)
  cairo_move_to(cr, x + w, y + h - L); cairo_line_to(cr, x + w, y + h); cairo_line_to(cr, x + w - L, y + h)
  cairo_move_to(cr, x + L, y + h);     cairo_line_to(cr, x, y + h);     cairo_line_to(cr, x, y + h - L)
  cairo_stroke(cr)
end

local function panel(p, title)
  col({ 0, 0, 0 }, BG_ALPHA)
  rect_fill(p.x, p.y, p.w, p.h)
  lw(1); col(ACC, FRAME_A * 0.4)
  cairo_new_path(cr); cairo_rectangle(cr, p.x, p.y, p.w, p.h); cairo_stroke(cr)
  lw(1.5); col(ACC, FRAME_A + 0.3)
  brackets(p.x, p.y, p.w, p.h, 12)
  text('▸ ' .. title, p.x + 14, p.y + 18, 8, DIM, 1)
end

local function gauge(cx, cy, r, frac, c, width)
  local a0, span = 0.75 * PI, 1.5 * PI
  lw(width); col(DIM, 0.22); arc(cx, cy, r, a0, a0 + span); cairo_stroke(cr)
  frac = math.max(0, math.min(1, frac))
  if frac > 0.004 then
    col(c, 0.95); arc(cx, cy, r, a0, a0 + span * frac); cairo_stroke(cr)
  end
end

local function spark(x, y, w, h, series, maxv, c)
  local n = #series
  lw(1); col(DIM, 0.3); line(x, y + h, x + w, y + h)
  if n < 2 then return end
  cairo_new_path(cr)
  local first
  for i = 1, n do
    local px = x + w - (n - i) / 59 * w
    local py = y + h - math.min(series[i] / maxv, 1) * h
    if i == 1 then cairo_move_to(cr, px, py); first = px else cairo_line_to(cr, px, py) end
  end
  lw(1.3); col(c, 0.95); cairo_stroke_preserve(cr)
  cairo_line_to(cr, x + w, y + h); cairo_line_to(cr, first, y + h); cairo_close_path(cr)
  col(c, 0.15); cairo_fill(cr)
end

-- ── data ────────────────────────────────────────────────────────────────────
local function refresh_fast()
  d.cpu = num('${cpu cpu0}')
  for i = 1, math.min(ncores, MAX_SPOKES) do d.core[i] = num('${cpu cpu' .. i .. '}') end
  d.memp, d.swapp = num('${memperc}'), num('${swapperc}')
  if d.iface then
    d.down = num('${downspeedf ' .. d.iface .. '}')
    d.up   = num('${upspeedf ' .. d.iface .. '}')
  else
    d.down, d.up = 0, 0
  end
  acc_d, acc_u, acc_n = acc_d + d.down, acc_u + d.up, acc_n + 1
end

local function refresh_slow()
  todo_load()
  d.fsp = num('${fs_used_perc /}')
  d.mem, d.memmax = str('${mem}'), str('${memmax}')
  d.swap, d.swapmax = str('${swap}'), str('${swapmax}')
  d.fsu, d.fss = str('${fs_used /}'), str('${fs_size /}')
  d.host, d.kernel = str('${nodename}'), str('${kernel}')
  d.uptime, d.load = str('${uptime_short}'), str('${loadavg}')
  d.freq = str('${freq_g 1}')
  local t = tonumber(slurp('/sys/class/thermal/thermal_zone0/temp') or '')
  d.temp = t and t / 1000 or 0
  d.iface = default_iface()
  if d.iface then
    d.ip = str('${addr ' .. d.iface .. '}')
    d.tdown, d.tup = str('${totaldown ' .. d.iface .. '}'), str('${totalup ' .. d.iface .. '}')
  end
  for i = 1, 5 do
    d.top[i]  = { name = str('${top name ' .. i .. '}'),     val = num('${top cpu ' .. i .. '}') }
    d.topm[i] = { name = str('${top_mem name ' .. i .. '}'), val = num('${top_mem mem ' .. i .. '}') }
  end
  hist[#hist + 1] = d.cpu
  if #hist > 60 then table.remove(hist, 1) end

  -- network: average rate since the last slow refresh, then connections
  local n = math.max(acc_n, 1)
  nd_hist[#nd_hist + 1], nu_hist[#nu_hist + 1] = acc_d / n, acc_u / n
  acc_d, acc_u, acc_n = 0, 0, 0
  if #nd_hist > 60 then table.remove(nd_hist, 1); table.remove(nu_hist, 1) end
  scan_conns()
  dns_spawn = 0
  for _, h in ipairs(tophosts) do h.label = host_label(h.key) end
end

-- ── panels ──────────────────────────────────────────────────────────────────
local function draw_clock(p)
  panel(p, 'CHRONO')
  local cx, cy, r = p.x + 56, p.y + 68, 36
  lw(1); col(ACC, 0.5); arc(cx, cy, r, 0, TAU); cairo_stroke(cr)
  col(ACC, 0.15);       arc(cx, cy, r - 10, 0, TAU); cairo_stroke(cr)
  for i = 0, 59 do
    local a = i / 60 * TAU - PI / 2
    local len = (i % 5 == 0) and 6 or 3
    col(ACC, (i % 5 == 0) and 0.8 or 0.35)
    line(cx + math.cos(a) * (r - len), cy + math.sin(a) * (r - len),
         cx + math.cos(a) * r,         cy + math.sin(a) * r)
  end
  local H, M, Sx = tonumber(os.date('%H')), tonumber(os.date('%M')), tonumber(os.date('%S'))
  local function hand(frac, len, width, c, a)
    local ang = frac * TAU - PI / 2
    lw(width); col(c, a)
    line(cx, cy, cx + math.cos(ang) * len, cy + math.sin(ang) * len)
  end
  hand(((H % 12) + M / 60) / 12, r * 0.50, 2.4, TXT, 0.95)
  hand((M + Sx / 60) / 60,       r * 0.76, 1.7, TXT, 0.95)
  hand(Sx / 60,                  r * 0.88, 1.0, ACC, 1)
  col(ACC, 1); arc(cx, cy, 2.3, 0, TAU); cairo_fill(cr)

  local tx = p.x + 112
  text(os.date(H12 and '%I:%M' or '%H:%M'), tx, p.y + 68, 34, TXT, 1, 'l', true)
  text(os.date(H12 and '%p' or ':%S'), tx + 106, p.y + 68, 14, ACC, 1)
  text(os.date('%A, %d %B %Y'), tx, p.y + 88, 11, DIM, 1)
  text(clip(d.host .. '  ·  up ' .. d.uptime, 34), tx, p.y + 104, 9, DIM, 0.8)
  text(clip(d.kernel, 22), p.x + p.w - 14, p.y + 18, 8, DIM, 0.7, 'r')
end

local function draw_cpu(p, phase)
  panel(p, 'CPU RADAR · ' .. ncores .. ' CORES')
  local cx, cy, R = p.x + 92, p.y + 108, 66
  local n = math.max(math.min(ncores, MAX_SPOKES), 3)

  lw(1)
  for i = 1, 4 do
    col(ACC, 0.10 + 0.03 * i); arc(cx, cy, R * i / 4, 0, TAU); cairo_stroke(cr)
  end
  for i = 0, n - 1 do
    local a = -PI / 2 + TAU * i / n
    col(ACC, 0.12); line(cx, cy, cx + math.cos(a) * R, cy + math.sin(a) * R)
    if n <= 16 then
      text(tostring(i + 1), cx + math.cos(a) * (R + 10), cy + math.sin(a) * (R + 10) + 3, 7, DIM, 0.9, 'c')
    end
  end
  text('50',  cx + 3, cy - R / 2 + 9, 7, DIM, 0.6)
  text('100', cx + 3, cy - R + 9,     7, DIM, 0.6)

  -- polygon
  local pts = {}
  for i = 0, n - 1 do
    local v = ease('c' .. i, d.core[i + 1] or 0, 0.3)
    local a = -PI / 2 + TAU * i / n
    pts[i + 1] = { cx + math.cos(a) * R * v / 100, cy + math.sin(a) * R * v / 100, v, a }
  end
  cairo_new_path(cr)
  for i, q in ipairs(pts) do
    if i == 1 then cairo_move_to(cr, q[1], q[2]) else cairo_line_to(cr, q[1], q[2]) end
  end
  cairo_close_path(cr)
  col(ACC, 0.20); cairo_fill_preserve(cr)
  lw(1.6); col(ACC, 0.9); cairo_stroke(cr)

  -- radar sweep (trailing wedge)
  for k = 0, 26 do
    local a = phase - k * 0.035
    cairo_new_path(cr); cairo_move_to(cr, cx, cy)
    cairo_arc(cr, cx, cy, R, a - 0.04, a); cairo_close_path(cr)
    col(ACC, 0.20 * (1 - k / 27)); cairo_fill(cr)
  end
  lw(1.5); col(ACC, 0.9)
  line(cx, cy, cx + math.cos(phase) * R, cy + math.sin(phase) * R)

  -- vertices pulse when the sweep passes
  for _, q in ipairs(pts) do
    local diff = math.abs(((phase - q[4]) + PI) % TAU - PI)
    local glow = math.max(0, 1 - diff / 0.7)
    col(level(q[3]), 0.55 + 0.45 * glow)
    arc(q[1], q[2], 2.2 + 2.0 * glow, 0, TAU); cairo_fill(cr)
  end
  col(ACC, 1); arc(cx, cy, 2.3, 0, TAU); cairo_fill(cr)

  -- readouts
  local x0 = p.x + 186
  local total = ease('cpu', d.cpu, 0.3)
  text('TOTAL', x0, p.y + 44, 8, DIM, 1)
  text(string.format('%.0f%%', total), x0, p.y + 82, 34, level(total), 1, 'l', true)
  text('FREQ  ' .. d.freq .. ' GHz', x0, p.y + 106, 9, TXT, 0.9)
  text(string.format('TEMP  %.0f°C', d.temp), x0, p.y + 122, 9, d.temp > 80 and WARN or TXT, 0.9)
  text('LOAD  ' .. d.load, x0, p.y + 138, 9, TXT, 0.9)

  text('HISTORY · 72s', p.x + 14, p.y + 208, 8, DIM, 1)
  spark(p.x + 14, p.y + 216, p.w - 28, 34, hist, 100, ACC)
end

local function draw_mem(p)
  panel(p, 'MEMORY · DISK')
  local cx, cy = p.x + 50, p.y + 70
  local ram = ease('ram',  d.memp, 0.2)
  local swp = ease('swap', d.swapp, 0.2)
  local dsk = ease('disk', d.fsp, 0.2)
  gauge(cx, cy, 36, ram / 100, level(ram), 5)
  gauge(cx, cy, 27, swp / 100, level(swp), 5)
  gauge(cx, cy, 18, dsk / 100, level(dsk), 5)
  text(string.format('%.0f', ram), cx, cy + 3, 9, TXT, 1, 'c', true)

  local x0 = p.x + 100
  local rows = {
    { 'RAM',  ram, d.mem .. ' / ' .. d.memmax },
    { 'SWAP', swp, d.swap .. ' / ' .. d.swapmax },
    { 'DISK', dsk, d.fsu .. ' / ' .. d.fss },
  }
  for i, rw in ipairs(rows) do
    local y = p.y + 40 + (i - 1) * 28
    text(rw[1], x0, y, 9, DIM, 1)
    text(string.format('%.0f%%', rw[2]), p.x + p.w - 14, y, 11, level(rw[2]), 1, 'r', true)
    text(rw[3], x0, y + 12, 8, TXT, 0.75)
  end
end

local function draw_net(p)
  panel(p, 'NETWORK')
  local cx, cy = p.x + 50, p.y + 70
  lw(1)
  for _, r in ipairs({ 36, 27, 18 }) do col(ACC, 0.08); arc(cx, cy, r, 0, TAU); cairo_stroke(cr) end
  col(ACC, 0.25); line(cx, cy - 40, cx, cy + 40)

  local function frac(kib) return math.min(math.log(1 + kib) / math.log(10) / 5, 1) end
  local fd, fu = ease('nd', frac(d.down), 0.25), ease('nu', frac(d.up), 0.25)

  lw(5)
  col(DIM, 0.22); arc(cx, cy, 36, PI / 2, 3 * PI / 2); cairo_stroke(cr)
  col(DIM, 0.22); arc(cx, cy, 36, -PI / 2, PI / 2);    cairo_stroke(cr)
  if fd > 0.004 then col(ACC, 0.95); arc(cx, cy, 36, PI / 2, PI / 2 + PI * fd); cairo_stroke(cr) end
  if fu > 0.004 then
    col(VIO, 0.95); cairo_new_path(cr)
    cairo_arc_negative(cr, cx, cy, 36, PI / 2, PI / 2 - PI * fu); cairo_stroke(cr)
  end
  text(clip(d.iface or 'n/a', 8), cx, cy + 3, 7, DIM, 1, 'c')

  local x0 = p.x + 100
  if not d.iface then
    text('NO LINK', x0, p.y + 54, 12, WARN, 1, 'l', true)
  else
    text('↓ ' .. fmt_rate(d.down) .. '/s', x0, p.y + 40, 12, ACC, 1, 'l', true)
    text('total ' .. d.tdown,              x0, p.y + 53, 8, TXT, 0.75)
    text('↑ ' .. fmt_rate(d.up) .. '/s',   x0, p.y + 72, 12, VIO, 1, 'l', true)
    text('total ' .. d.tup,                x0, p.y + 85, 8, TXT, 0.75)
    text('IP',                             x0, p.y + 104, 8, DIM, 1)
    text(d.ip,                             x0 + 18, p.y + 104, 9, TXT, 0.9)
  end

  -- history: download (cyan) and upload (violet) on one shared scale
  local peak = 10
  for i = 1, #nd_hist do peak = math.max(peak, nd_hist[i], nu_hist[i] or 0) end
  text('HISTORY · 72s', p.x + 14, p.y + 124, 8, DIM, 1)
  text('peak ' .. fmt_rate(peak) .. '/s', p.x + p.w - 14, p.y + 124, 8, DIM, 1, 'r')
  spark(p.x + 14, p.y + 130, p.w - 28, 28, nu_hist, peak, VIO)
  spark(p.x + 14, p.y + 130, p.w - 28, 28, nd_hist, peak, ACC)

  -- top remote hosts | top service ports (established TCP connections)
  col(ACC, 0.15); line(p.x + 10, p.y + 166, p.x + p.w - 10, p.y + 166)
  text('▸ REMOTE HOSTS · ' .. nconn .. ' conn', p.x + 14, p.y + 178, 8, DIM, 1)
  text('▸ PORTS', p.x + 198, p.y + 178, 8, DIM, 1)
  col(ACC, 0.12); line(p.x + 190, p.y + 170, p.x + 190, p.y + p.h - 8)
  if #tophosts == 0 then
    text('no active connections', p.x + 14, p.y + 194, 8, DIM, 0.8)
  end
  for i, h in ipairs(tophosts) do
    local y = p.y + 191 + (i - 1) * 13
    text(clip_tail(h.label or h.key, 27), p.x + 14, y, 8, TXT, 0.9)
    text(tostring(h.n), p.x + 178, y, 8, ACC, 1, 'r')
  end
  for i, e in ipairs(topports) do
    local y = p.y + 191 + (i - 1) * 13
    local svc = SERVICES[e.key]
    text(tostring(e.key) .. (svc and (' ' .. svc) or ''), p.x + 198, y, 8, TXT, 0.9)
    text(tostring(e.n), p.x + p.w - 14, y, 8, ACC, 1, 'r')
  end
end

local function proc_col(p, x0, label, list)
  text(label, x0, p.y + 32, 7, DIM, 0.9)
  for i = 1, 5 do
    local e = list[i]
    if e then
      local y = p.y + 46 + (i - 1) * 14
      text(e.name:sub(1, 9), x0, y, 9, TXT, 0.95)
      col(DIM, 0.2); rect_fill(x0 + 54, y - 6, 44, 4)
      col(level(e.val), 0.9); rect_fill(x0 + 54, y - 6, 44 * math.min(e.val, 100) / 100, 4)
      text(string.format('%.1f%%', e.val), x0 + 138, y, 9, level(e.val), 1, 'r')
    end
  end
end

local function draw_proc(p)
  panel(p, 'TOP PROCESSES')
  proc_col(p, p.x + 14,  'BY CPU', d.top)
  proc_col(p, p.x + 168, 'BY MEM', d.topm)
  col(ACC, 0.12); line(p.x + 160, p.y + 26, p.x + 160, p.y + p.h - 8)
end

local function draw_todo(p)
  local open = 0
  for _, it in ipairs(todos) do if not it.done then open = open + 1 end end
  panel(p, 'TASKS · ' .. open .. ' OPEN')
  if #todos > VISIBLE then
    text(string.format('+%d more', #todos - VISIBLE), p.x + p.w - 14, p.y + 18, 8, DIM, 0.8, 'r')
  end
  if #todos == 0 then
    text('no tasks · add lines to ~/.config/conky/todo.txt', p.x + 14, p.y + 44, 8, DIM, 0.8)
    return
  end
  for r = 1, VISIBLE do
    local it = todos[r]
    if it then
      local y = p.y + 38 + (r - 1) * 17
      lw(1); col(it.done and ACC or DIM, 0.9)
      cairo_new_path(cr); cairo_rectangle(cr, p.x + 14.5, y - 8.5, 8, 8); cairo_stroke(cr)
      if it.done then col(ACC, 1); rect_fill(p.x + 16.5, y - 6.5, 4, 4) end
      local label = clip(it.text, 42)
      text(label, p.x + 30, y, 9, it.done and DIM or TXT, it.done and 0.55 or 0.95)
      if it.done then
        local n = (utf8 and utf8.len(label)) or #label
        col(DIM, 0.6); line(p.x + 30, y - 3, p.x + 30 + n * 5.4, y - 3)
      end
    end
  end
end

-- ── entry point ─────────────────────────────────────────────────────────────
function conky_main()
  if conky_window == nil then return end
  local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable,
    conky_window.visual, conky_window.width, conky_window.height)
  cr = cairo_create(cs)
  S = conky_window.width / BASE_W
  cairo_scale(cr, S, S)
  cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
  cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND)

  -- one-time: make the window ignore the mouse (empty X11 input region)
  if CLICK_THROUGH and not shaped and conky_window.window then
    shaped = true
    os.execute(string.format('python3 "%s/.config/conky/clickthrough.py" %d >/dev/null 2>&1 &',
      os.getenv('HOME') or '', conky_window.window))
  end

  ncores = ncores or count_cores()
  frame = frame + 1
  if not ready or frame % 3 == 1 then refresh_slow() end   -- ~every 1.2 s
  refresh_fast()                                           -- every frame
  ready = true

  local up = tonumber((slurp('/proc/uptime') or '0'):match('^(%S+)')) or 0
  local phase = (up % 4) / 4 * TAU - PI / 2

  draw_clock(P.clock)
  draw_cpu(P.cpu, phase)
  draw_mem(P.mem)
  draw_net(P.net)
  draw_proc(P.proc)
  draw_todo(P.todo)

  cairo_destroy(cr); cairo_surface_destroy(cs); cr = nil
end
