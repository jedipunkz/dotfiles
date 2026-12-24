-- ウィンドウレイアウト保存/復元モジュール
-- 接続中モニターセット（全スクリーン UUID のソート連結）別にウィンドウ配置を保存・復元
-- 復元時、保存されたアプリが未起動なら起動してから配置する
-- マルチモニター・全Spaces対応

local hyper = {"ctrl", "cmd"}

local WINDOW_LAYOUTS_FILE = os.getenv("HOME") .. "/.hammerspoon/window_layouts.json"

local CHROME_BUNDLE_ID = "com.google.Chrome"
local CHROME_LOCAL_STATE = os.getenv("HOME") .. "/Library/Application Support/Google/Chrome/Local State"

-- ウィンドウを開いている Chrome プロファイル一覧を Local State から読む
-- 読めない場合 (Hammerspoon に Full Disk Access が無い等) は nil
local function chromeActiveProfiles()
  local file = io.open(CHROME_LOCAL_STATE, "r")
  if not file then
    return nil
  end
  local content = file:read("*all")
  file:close()

  local ok, j = pcall(hs.json.decode, content)
  if not ok or type(j) ~= "table" or type(j.profile) ~= "table" then
    return nil
  end
  return j.profile.last_active_profiles or {}
end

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
-- moveToSpace が true のときだけ保存時の Space へ移動する
local function placeWindow(win, data, moveToSpace)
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
  if moveToSpace and data.spaceID then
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

-- 保存データを現在のウィンドウに適用。復元数と未マッチの保存レコードを返す
local function applyLayout(savedWindows)
  local allWindows = getAllWindows()
  local restoredWindowIDs = {}
  local matchedKeys = {}
  local restoredCount = 0

  -- フェーズ1: bundleID + タイトル完全一致で復元（同一ウィンドウと確信できるためSpace移動も行う）
  for key, data in pairs(savedWindows) do
    for _, win in ipairs(allWindows) do
      local app = win:application()
      if app and app:bundleID() == data.bundleID
          and not restoredWindowIDs[win:id()]
          and win:title() == data.title then
        placeWindow(win, data, true)
        restoredWindowIDs[win:id()] = true
        matchedKeys[key] = true
        restoredCount = restoredCount + 1
        break
      end
    end
  end

  -- フェーズ2: タイトル不一致分を bundleID + 同一Space で復元
  -- 保存時と同じSpaceにあるウィンドウだけを動かす。別Spaceのウィンドウ（例: 裏のSpaceの
  -- 別プロファイルChrome）を誤マッチで手前のSpaceへ引っ張らないため、Space移動はしない
  for key, data in pairs(savedWindows) do
    if not matchedKeys[key] then
      for _, win in ipairs(allWindows) do
        local app = win:application()
        if app and app:bundleID() == data.bundleID and not restoredWindowIDs[win:id()] then
          local spaces = hs.spaces.windowSpaces(win:id())
          local winSpace = spaces and spaces[1] or nil
          if winSpace == data.spaceID then
            placeWindow(win, data, false)
            restoredWindowIDs[win:id()] = true
            matchedKeys[key] = true
            restoredCount = restoredCount + 1
            break
          end
        end
      end
    end
  end

  local unmatched = {}
  for key, data in pairs(savedWindows) do
    if not matchedKeys[key] then
      table.insert(unmatched, data)
    end
  end

  return restoredCount, unmatched
end

-- 未マッチの保存レコード分だけ新規ウィンドウを作って配置する
-- 作れるのは空ウィンドウで、タブの中身までは復元できない
-- Chrome は保存時のプロファイルのうち閉じているものをプロファイル指定で開く
local function fillMissingWindows(unmatched, chromeProfiles)
  if #unmatched == 0 then return end

  -- 作成前の既存ウィンドウIDを記録し、作成後の差分だけを配置対象にする
  local beforeIDs = {}
  for _, win in ipairs(getAllWindows()) do
    beforeIDs[win:id()] = true
  end

  -- Chrome の不足数を数える
  local chromeDeficit = 0
  for _, data in ipairs(unmatched) do
    if data.bundleID == CHROME_BUNDLE_ID then
      chromeDeficit = chromeDeficit + 1
    end
  end

  -- 保存時に開いていたのに今閉じている Chrome プロファイルを、不足数を上限に開く
  local openedProfiles = 0
  if chromeDeficit > 0 and chromeProfiles and #chromeProfiles > 0 then
    local activeSet = {}
    if hs.application.get(CHROME_BUNDLE_ID) then
      for _, p in ipairs(chromeActiveProfiles() or {}) do
        activeSet[p] = true
      end
    end
    for _, p in ipairs(chromeProfiles) do
      if openedProfiles >= chromeDeficit then break end
      if not activeSet[p] then
        hs.task.new("/usr/bin/open", nil,
          {"-na", "Google Chrome", "--args", "--profile-directory=" .. p}):start()
        openedProfiles = openedProfiles + 1
      end
    end
  end

  -- 残りはメニューの新規ウィンドウで作成 (Chrome は最後に使ったプロファイルで開く)
  -- ponytail: メニュー名は英/日の "New Window" 系のみ対応。Lua パターンに | は無いため
  -- 候補名を順に完全一致で試す。他の名前のアプリ (Finder 等) が必要になったら候補に追加する
  local NEW_WINDOW_MENU_TITLES = {"New Window", "新規ウインドウ", "新規ウィンドウ"}
  local function openNewWindow(app)
    for _, title in ipairs(NEW_WINDOW_MENU_TITLES) do
      if app:selectMenuItem(title) then
        return true
      end
    end
    return false
  end

  local pending = {}
  local chromeCovered = openedProfiles
  for _, data in ipairs(unmatched) do
    if data.bundleID == CHROME_BUNDLE_ID and chromeCovered > 0 then
      -- プロファイル起動で賄う分。どのウィンドウがどのプロファイルかは外から判別
      -- できないため、保存レコードとの対応は順不同になる
      chromeCovered = chromeCovered - 1
      table.insert(pending, data)
    else
      local app = hs.application.get(data.bundleID)
      if app and openNewWindow(app) then
        table.insert(pending, data)
      end
    end
  end
  if #pending == 0 then return end

  -- ponytail: 固定待ち1回。プロファイル起動は cold start がありうるため長め
  local delay = (openedProfiles > 0) and 6 or 2
  hs.timer.doAfter(delay, function()
    local newWindows = {}
    for _, win in ipairs(getAllWindows()) do
      if not beforeIDs[win:id()] then
        table.insert(newWindows, win)
      end
    end

    local usedIDs = {}
    local filledCount = 0
    for _, data in ipairs(pending) do
      for _, win in ipairs(newWindows) do
        local app = win:application()
        if app and app:bundleID() == data.bundleID and not usedIDs[win:id()] then
          placeWindow(win, data, true)
          usedIDs[win:id()] = true
          filledCount = filledCount + 1
          break
        end
      end
    end
    hs.alert.show("不足分を新規作成: " .. filledCount .. " / " .. #pending .. " ウィンドウ")
  end)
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
  layouts[key] = {
    windows = savedWindows,
    -- 保存時にウィンドウを開いていた Chrome プロファイル (Local State が読めなければ nil)
    chromeProfiles = chromeActiveProfiles()
  }

  if saveWindowLayouts(layouts) then
    hs.alert.show("保存: " .. count .. " ウィンドウ (" .. getMonitorSetLabel() .. ")")
  end
end)

-- ctrl+cmd+]: 現在のモニターセットに対応する位置を復元。未起動アプリは起動してから配置
hs.hotkey.bind(hyper, "]", function()
  local key = getMonitorSetKey()
  local layouts = loadWindowLayouts()
  local entry = layouts[key]
  -- 旧形式 (ウィンドウレコードのフラットな map) との互換
  local savedWindows = entry and (entry.windows or entry)
  local chromeProfiles = (entry and entry.windows) and entry.chromeProfiles or nil

  if not savedWindows or next(savedWindows) == nil then
    hs.alert.show("保存されたレイアウトがありません (" .. getMonitorSetLabel() .. ")")
    return
  end

  -- 未起動アプリを起動（bundleID単位）
  -- Chrome はプロファイル情報があれば fillMissingWindows がプロファイル単位で開くため除外
  local launchedCount = 0
  local seenBundleIDs = {}
  for _, data in pairs(savedWindows) do
    if data.bundleID and not seenBundleIDs[data.bundleID] then
      seenBundleIDs[data.bundleID] = true
      local skipChrome = data.bundleID == CHROME_BUNDLE_ID and chromeProfiles and #chromeProfiles > 0
      if not skipChrome and not hs.application.get(data.bundleID) then
        hs.application.launchOrFocusByBundleID(data.bundleID)
        launchedCount = launchedCount + 1
      end
    end
  end

  local savedCount = 0
  for _ in pairs(savedWindows) do
    savedCount = savedCount + 1
  end

  local restoredCount, unmatched = applyLayout(savedWindows)
  hs.alert.show("復元: " .. restoredCount .. " / " .. savedCount .. " ウィンドウ")

  -- 起動したアプリのウィンドウ出現を待って再適用し、それでも足りない分は新規作成する
  -- ponytail: 固定4秒待ちの1回リトライ。起動が遅いアプリを拾えない場合は hs.timer.waitUntil 化
  if launchedCount > 0 then
    hs.timer.doAfter(4, function()
      local retriedCount, stillUnmatched = applyLayout(savedWindows)
      hs.alert.show("再復元: " .. retriedCount .. " / " .. savedCount .. " ウィンドウ")
      fillMissingWindows(stillUnmatched, chromeProfiles)
    end)
  else
    fillMissingWindows(unmatched, chromeProfiles)
  end
end)
