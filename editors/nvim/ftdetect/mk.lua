local function detect_package(path)
  local manifest = vim.fs.find('pkg.mk', {
    path = vim.fs.dirname(path),
    upward = true,
    type = 'file',
  })[1]
  local file = manifest and io.open(manifest, 'r')
  if not file then
    return
  end

  -- Make projects can have a pkg.mk too. Look for the Mk declaration.
  for line in file:lines() do
    local declaration = line:gsub('^\239\187\191', ''):gsub('^%s*export%s+', '')
    if declaration:match('^%s*const%s+Package%s*[:=]') then
      file:close()
      return 'mk'
    end
  end
  file:close()
end

-- A pattern can decline a match and leave Neovim's .mk extension rule intact.
vim.filetype.add({ pattern = { ['.*%.mk'] = detect_package } })
