-- ウィンドウレイアウト保存/復元モジュール
-- 接続中モニターセット（全スクリーン UUID のソート連結）別にウィンドウ配置を保存・復元
-- 復元時、保存されたアプリが未起動なら起動してから配置する
-- マルチモニター・全Spaces対応

local hyper = {"ctrl", "cmd"}

local WINDOW_LAYOUTS_FILE = os.getenv("HOME") .. "/.hammerspoon/window_layouts.json"

-- JSONファイルからレイアウトを読み込む
local function loadWindowLayouts()
  local file = io.open(WINDOW_LAYOUTS_FILE, "r")
  if not file then
    return {}
  end

  local content = file:read("*all")
  file:close()

  if content == "" then
    return {}
  end

  local success, layouts = pcall(hs.json.decode, content)
  if success then
    return layouts
  else
    hs.alert.show("レイアウトファイルの読み込みに失敗")
    return {}
  end
end

-- JSONファイルにレイアウトを保存
local function saveWindowLayouts(layouts)
  local success, jsonString = pcall(hs.json.encode, layouts)
  if not success then
    hs.alert.show("JSONエンコードに失敗")
    return false
  end

  local file = io.open(WINDOW_LAYOUTS_FILE, "w")
  if not file then
    hs.alert.show("ファイルの書き込みに失敗")
    return false
  end

  file:write(jsonString)
  file:close()
  return true
end

-- 接続中モニターセットの識別キー（UUID をソートして連結）
local function getMonitorSetKey()
  local uuids = {}
  for _, screen in ipairs(hs.screen.allScreens()) do
    table.insert(uuids, screen:getUUID())
  end
  table.sort(uuids)
  return table.concat(uuids, "+")
end

-- モニターセットの表示名（アラート用）
local function getMonitorSetLabel()
  local names = {}
  for _, screen in ipairs(hs.screen.allScreens()) do
    table.insert(names, screen:name())
  end
  table.sort(names)
  return table.concat(names, " + ")
end

-- 保存されたスクリーン情報から適切なスクリーンを見つける
local function findScreen(savedScreenUUID, savedScreenName)
  -- まずUUIDで探す
  if savedScreenUUID then
    for _, screen in ipairs(hs.screen.allScreens()) do
      if screen:getUUID() == savedScreenUUID then
        return screen
      end
    end
  end

  -- UUIDで見つからなければ名前で探す
  if savedScreenName then
    for _, screen in ipairs(hs.screen.allScreens()) do
      if screen:name() == savedScreenName then
        return screen
      end
    end
  end

  -- それでも見つからなければメインスクリーンを返す
  return hs.screen.mainScreen()
end

-- 全Spacesのウィンドウを取得（現在のSpace + 他のSpaces）
local function getAllWindows()
  local wf_current = hs.window.filter.new():setCurrentSpace(true)
  local wf_other = hs.window.filter.new():setCurrentSpace(false)

  local allWindows = {}
  for _, win in ipairs(wf_other:getWindows()) do
    table.insert(allWindows, win)
  end
  for _, win in ipairs(wf_current:getWindows()) do
    table.insert(allWindows, win)
  end
  return allWindows
end

-- 1ウィンドウを保存データの位置へ移動
local function placeWindow(win, data)
  local targetScreen = findScreen(data.screenUUID, data.screenName)
  local screenFrame = targetScreen:frame()

  -- 相対位置が保存されている場合はそれを使用、なければ絶対座標を使用
  local newFrame
  if data.relativeX and data.relativeY and data.relativeW and data.relativeH then
    newFrame = {
      x = screenFrame.x + (screenFrame.w * data.relativeX),
      y = screenFrame.y + (screenFrame.h * data.relativeY),
      w = screenFrame.w * data.relativeW,
      h = screenFrame.h * data.relativeH
    }
  else
    newFrame = {x = data.x, y = data.y, w = data.w, h = data.h}
  end

  win:setFrame(newFrame)

  -- Spacesへの移動（保存時のSpaceがまだ存在する場合のみ）
  if data.spaceID then
    for _, screenSpaces in pairs(hs.spaces.allSpaces()) do
      for _, spaceID in ipairs(screenSpaces) do
        if spaceID == data.spaceID then
          hs.spaces.moveWindowToSpace(win:id(), data.spaceID)
          return
        end
      end
    end
  end
end

-- 保存データを現在のウィンドウに適用。復元数を返す
local function applyLayout(savedWindows)
  local allWindows = getAllWindows()
  local restoredWindowIDs = {}
  local restoredCount = 0

  -- フェーズ1: bundleID + タイトル完全一致で復元
  for _, data in pairs(savedWindows) do
    for _, win in ipairs(allWindows) do
      local app = win:application()
      if app and app:bundleID() == data.bundleID
          and not restoredWindowIDs[win:id()]
          and win:title() == data.title then
        placeWindow(win, data)
        restoredWindowIDs[win:id()] = true
        restoredCount = restoredCount + 1
        break
      end
    end
  end

  -- フェーズ2: タイトルが一致しなかったものをbundleIDだけで復元
  for _, data in pairs(savedWindows) do
    for _, win in ipairs(allWindows) do
      local app = win:application()
      if app and app:bundleID() == data.bundleID and not restoredWindowIDs[win:id()] then
        placeWindow(win, data)
        restoredWindowIDs[win:id()] = true
        restoredCount = restoredCount + 1
        break
      end
    end
  end

  return restoredCount
end

-- ctrl+cmd+[: 全ウィンドウの位置を現在のモニターセットで保存
hs.hotkey.bind(hyper, "[", function()
  local key = getMonitorSetKey()
  local savedWindows = {}
  local count = 0

  for _, win in ipairs(getAllWindows()) do
    local app = win:application()
    if app and win:isStandard() then
      local frame = win:frame()
      local screen = win:screen()
      local screenFrame = screen:frame()

      -- Spaces情報を取得
      local spaces = hs.spaces.windowSpaces(win:id())
      local spaceID = spaces and spaces[1] or nil

      savedWindows[app:bundleID() .. ":" .. win:title()] = {
        bundleID = app:bundleID(),
        appName = app:name(),
        title = win:title(),
        -- 絶対座標（相対位置が無い旧データとの互換のため残す）
        x = frame.x,
        y = frame.y,
        w = frame.w,
        h = frame.h,
        -- スクリーン情報
        screenUUID = screen:getUUID(),
        screenName = screen:name(),
        -- スクリーン内相対位置（0.0 ~ 1.0）
        relativeX = (frame.x - screenFrame.x) / screenFrame.w,
        relativeY = (frame.y - screenFrame.y) / screenFrame.h,
        relativeW = frame.w / screenFrame.w,
        relativeH = frame.h / screenFrame.h,
        -- Spaces情報
        spaceID = spaceID
      }
      count = count + 1
    end
  end

  local layouts = loadWindowLayouts()
  layouts[key] = savedWindows

  if saveWindowLayouts(layouts) then
    hs.alert.show("保存: " .. count .. " ウィンドウ (" .. getMonitorSetLabel() .. ")")
  end
end)

-- ctrl+cmd+]: 現在のモニターセットに対応する位置を復元。未起動アプリは起動してから配置
hs.hotkey.bind(hyper, "]", function()
  local key = getMonitorSetKey()
  local layouts = loadWindowLayouts()
  local savedWindows = layouts[key]

  if not savedWindows or next(savedWindows) == nil then
    hs.alert.show("保存されたレイアウトがありません (" .. getMonitorSetLabel() .. ")")
    return
  end

  -- 未起動アプリを起動（bundleID単位）
  local launchedCount = 0
  local seenBundleIDs = {}
  for _, data in pairs(savedWindows) do
    if data.bundleID and not seenBundleIDs[data.bundleID] then
      seenBundleIDs[data.bundleID] = true
      if not hs.application.get(data.bundleID) then
        hs.application.launchOrFocusByBundleID(data.bundleID)
        launchedCount = launchedCount + 1
      end
    end
  end

  local savedCount = 0
  for _ in pairs(savedWindows) do
    savedCount = savedCount + 1
  end

  local restoredCount = applyLayout(savedWindows)
  hs.alert.show("復元: " .. restoredCount .. " / " .. savedCount .. " ウィンドウ")

  -- 起動したアプリのウィンドウ出現を待って再適用
  -- ponytail: 固定4秒待ちの1回リトライ。起動が遅いアプリを拾えない場合は hs.timer.waitUntil 化
  if launchedCount > 0 then
    hs.timer.doAfter(4, function()
      local retriedCount = applyLayout(savedWindows)
      hs.alert.show("再復元: " .. retriedCount .. " / " .. savedCount .. " ウィンドウ")
    end)
  end
end)
