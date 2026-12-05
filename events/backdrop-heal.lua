-- Tự chữa "nền đen" khi cache blob của WezTerm bị xoá trong lúc WezTerm đang chạy.
--
-- Nguyên nhân gốc (đọc từ source WezTerm, bản đang cài ee0c04e7):
--   * WezTerm giải mã ảnh nền thành RGBA và cất mỗi frame thành file
--     ~/Library/Caches/wezterm/wezterm-blob-lease-XXXXXXXX/sha256-<hash> (mỗi process GUI một thư mục).
--   * MỖI lần config reload (Cmd+., resize, đổi tmux session, set_config_overrides...) texture
--     atlas được dựng lại và frame được đọc lại từ các file đó.
--   * Nếu có gì đó xoá thư mục này (đã xảy ra ngày 2026-11-29, chưa rõ thủ phạm), WezTerm thay
--     frame bằng ảnh toàn số 0 → nền đen, và chỉ log MỘT lần
--     "frame data error: Storage location ... may be corrupt: No such file or directory".
--   * Cmd+. / Cmd+B không cứu được: ảnh nào đã từng hiện đều nằm trong cache giải mã của
--     WezTerm (key = sha256 nội dung file), cache này sống qua mọi reload và trỏ vào file đã mất.
--
-- Module này mỗi CHECK_INTERVAL giây kiểm tra cache blob; thấy bị xoá thì tăng "thế hệ heal"
-- → BackDrops:source_path() nạp ảnh qua bản sao khác byte → WezTerm giải mã lại, ghi lại file
-- frame → ảnh hiện lại, không cần restart.
local wezterm = require('wezterm')
local platform = require('utils.platform')
local backdrops = require('utils.backdrops')

local M = {}

local CHECK_INTERVAL = 5 -- giây giữa hai lần kiểm tra
local EMPTY_STRIKES = 2 -- số lần liên tiếp thấy cache rỗng trong khi đang hiện ảnh
local MIN_HEAL_GAP = 30 -- giây tối thiểu giữa hai lần heal
local MAX_FAILED_HEALS = 3 -- heal liên tiếp mà cache vẫn rỗng → dừng, báo restart
local SENTINEL = '.backdrop-heal-sentinel'

local G = wezterm.GLOBAL

---Thư mục CACHE_DIR của WezTerm (dirs_next::cache_dir() .. '/wezterm').
---@return string
local function cache_root()
   if platform.is_mac then
      return wezterm.home_dir .. '/Library/Caches/wezterm'
   elseif platform.is_win then
      return (os.getenv('LOCALAPPDATA') or (wezterm.home_dir .. '/AppData/Local')) .. '/wezterm'
   end
   return (os.getenv('XDG_CACHE_HOME') or (wezterm.home_dir .. '/.cache')) .. '/wezterm'
end

---@param dir string
---@return string[]
local function list(dir)
   local ok, entries = pcall(wezterm.read_dir, dir)
   if ok and type(entries) == 'table' then
      return entries
   end
   return {}
end

local function file_exists(path)
   local f = io.open(path, 'r')
   if f then
      f:close()
      return true
   end
   return false
end

---Tập thư mục lease đã cắm sentinel; lưu dạng chuỗi trong wezterm.GLOBAL để sống qua reload.
---@return table<string, boolean>
local function planted_get()
   local set = {}
   for dir in (G.backdrop_heal_planted or ''):gmatch('[^\n]+') do
      set[dir] = true
   end
   return set
end

---@param set table<string, boolean>
local function planted_put(set)
   local dirs = {}
   for dir in pairs(set) do
      table.insert(dirs, dir)
   end
   table.sort(dirs)
   G.backdrop_heal_planted = table.concat(dirs, '\n')
end

---Window có đang hiện ảnh (không phải focus mode / chỉ màu) không.
---@param window any
---@return boolean
local function shows_image(window)
   local overrides = window:get_config_overrides()
   local bg = overrides and overrides.background
   if bg == nil then
      -- Chưa có override → đang dùng background của config gốc (initial_options).
      return #backdrops.images > 0 and not backdrops.focus_on
   end
   for _, layer in ipairs(bg) do
      if type(layer) == 'table' and type(layer.source) == 'table' and layer.source.File then
         return true
      end
   end
   return false
end

---Xoá bản sao heal của process này từ thế hệ < keep_from (giữ thế hệ ngay trước cho an toàn).
---@param keep_from number
local function prune_copies(keep_from)
   local prefix = G.backdrop_heal_token .. '-g'
   for _, path in ipairs(list(backdrops.heal_dir)) do
      local name = path:match('([^/]+)$') or ''
      if name:sub(1, #prefix) == prefix then
         local gen = tonumber(name:sub(#prefix + 1):match('^(%d+)%-'))
         if gen and gen < keep_from then
            os.remove(path)
         end
      end
   end
end

---Nạp lại ảnh nền của mọi window qua bản sao thế hệ mới.
---@param reason string
local function heal(reason)
   if not G.backdrop_heal_token then
      G.backdrop_heal_token = string.format('%d%04d', os.time(), math.random(0, 9999))
   end
   wezterm.run_child_process({ 'mkdir', '-p', backdrops.heal_dir })

   local gen = backdrops:heal_generation() + 1
   G.backdrop_heal_gen = gen
   G.backdrop_heal_last = os.time()
   G.backdrop_heal_failures = (tonumber(G.backdrop_heal_failures) or 0) + 1
   wezterm.log_warn(
      string.format('backdrop-heal: %s → reloading backdrops as generation %d', reason, gen)
   )

   local notified = false
   for _, window in ipairs(wezterm.gui.gui_windows()) do
      local overrides = window:get_config_overrides() or {}
      local changed = false
      if overrides.background == nil then
         if shows_image(window) then
            overrides.background = backdrops:current_options()
            changed = true
         end
      else
         for _, layer in ipairs(overrides.background) do
            local src = type(layer) == 'table' and layer.source
            local file = type(src) == 'table' and src.File
            if type(file) == 'table' then
               file = file.path
            end
            if type(file) == 'string' then
               src.File = backdrops:source_path(backdrops:original_path(file))
               changed = true
            end
         end
      end
      if changed then
         window:set_config_overrides(overrides)
         if not notified then
            window:toast_notification(
               'WezTerm',
               'Backdrop cache was wiped by another process; backdrops reloaded.',
               nil,
               4000
            )
            notified = true
         end
      end
   end

   prune_copies(gen - 1)
end

---@param window any
local function check(window)
   local now = os.time()
   local planted = planted_get()
   local wiped

   -- (A) Sentinel đã cắm mà biến mất → có thứ khác xoá file trong cache của WezTerm
   --     (WezTerm chỉ đụng tới file sha256-* / new-* của nó).
   for dir in pairs(planted) do
      if not file_exists(dir .. '/' .. SENTINEL) then
         wiped = 'blob cache dir wiped: ' .. dir
         planted[dir] = nil
      end
   end

   local blobs = 0
   for _, dir in ipairs(list(cache_root())) do
      if dir:match('wezterm%-blob%-lease%-[^/\\]+$') then
         local n = 0
         for _, path in ipairs(list(dir)) do
            if path:match('sha256%-%x+$') then
               n = n + 1
            end
         end
         blobs = blobs + n
         if n > 0 and not planted[dir] then
            local f = io.open(dir .. '/' .. SENTINEL, 'w')
            if f then
               f:write('planted by ~/.config/wezterm/events/backdrop-heal.lua\n')
               f:close()
               planted[dir] = true
            end
         end
      end
   end
   planted_put(planted)

   -- (B) Đang hiện ảnh mà cache không còn frame nào → chắc chắn đang vẽ nền đen.
   local image_on = false
   for _, gw in ipairs(wezterm.gui.gui_windows()) do
      if shows_image(gw) then
         image_on = true
         break
      end
   end
   if blobs > 0 then
      G.backdrop_heal_failures = 0
   end
   local strikes = (image_on and blobs == 0) and ((tonumber(G.backdrop_heal_strikes) or 0) + 1) or 0
   G.backdrop_heal_strikes = strikes
   if not wiped and strikes >= EMPTY_STRIKES then
      wiped = 'no decoded frames left in blob cache while a backdrop image is shown'
   end

   if not wiped or not image_on then
      return
   end
   if now - (tonumber(G.backdrop_heal_last) or 0) < MIN_HEAL_GAP then
      return
   end
   if (tonumber(G.backdrop_heal_failures) or 0) >= MAX_FAILED_HEALS then
      if not G.backdrop_heal_gave_up then
         G.backdrop_heal_gave_up = true
         wezterm.log_error('backdrop-heal: healing keeps failing; restart WezTerm')
         window:toast_notification('WezTerm', 'Backdrop cache broken; restart WezTerm.', nil, 6000)
      end
      return
   end
   G.backdrop_heal_strikes = 0
   heal(wiped)
end

M.setup = function()
   wezterm.on('update-status', function(window, _pane)
      local now = os.time()
      if now - (tonumber(G.backdrop_heal_checked) or 0) < CHECK_INTERVAL then
         return
      end
      G.backdrop_heal_checked = now
      local ok, err = pcall(check, window)
      if not ok then
         wezterm.log_warn('backdrop-heal: ' .. tostring(err))
      end
   end)
end

return M
