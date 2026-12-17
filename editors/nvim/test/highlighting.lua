-- Run from the repository root with nvim --headless -u NONE -l editors/nvim/test/highlighting.lua
local repo = vim.fn.getcwd()
vim.opt.runtimepath:prepend(repo .. '/editors/nvim')
vim.cmd('filetype plugin on')
vim.cmd('syntax enable')

local function open(path, filetype)
  vim.cmd.edit(vim.fn.fnameescape(path))
  assert(vim.bo.filetype == filetype, ('%s: expected %s, got %s'):format(path, filetype, vim.bo.filetype))
  assert(#vim.lsp.get_clients({ bufnr = 0 }) == 0, 'unexpected language server')
end

-- Check every byte in the token, including string prefixes and number exponents.
local function expect(line_text, token, group)
  for row, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if line:find(line_text, 1, true) then
      local first, last = line:find(token, 1, true)
      assert(first, 'missing token: ' .. token)
      for col = first, last do
        local name = vim.fn.synIDattr(vim.fn.synID(row, col, 1), 'name')
        assert(name == group, ('%s:%d:%d (%s): expected %q, got %q')
          :format(vim.api.nvim_buf_get_name(0), row, col, token, group, name))
      end
      return
    end
  end
  error('missing source line containing: ' .. line_text)
end

local notes = repo .. '/Dogfoods/notes'
open(notes .. '/pkg.mk', 'mk')
expect('const Package', 'const', 'mkDeclaration')
open(notes .. '/src/main/main.mk', 'mk')
assert(vim.bo.commentstring == '// %s')
expect('// Why:', 'Why:', 'mkComment')
expect('/// The command line.', 'The command line.', 'mkDocComment')
expect('struct Options', 'struct', 'mkDeclaration')
expect('const BadUsage: int = 2', 'int', 'mkType')
expect('const BadUsage: int = 2', '2', 'mkNumber')
expect('import FILE', 'import', 'mkMultilineString')
expect('export Main(', 'export', 'mkDeclaration')
expect('return BadUsage', 'return', 'mkKeyword')
open(notes .. '/src/main/data.mk', 'mk')
expect('from := store.Store.Of', 'from', '')
assert(vim.api.nvim_get_hl(0, { name = 'mkMultilineString' }).link == 'String')

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, 'p')
vim.fn.writefile({ '# Common build flags', 'CFLAGS += $(PKG_FLAGS)' }, dir .. '/flags.mk')
vim.cmd.cd(vim.fn.fnameescape(notes))
open(dir .. '/flags.mk', 'make')
local comment = vim.fn.synIDtrans(vim.fn.synID(1, 3, 1))
assert(comment == vim.fn.synIDtrans(vim.fn.hlID('Comment')), 'missing Make comment highlighting')
vim.fn.writefile({ 'PKG_FLAGS += -g' }, dir .. '/pkg.mk')
open(dir .. '/pkg.mk', 'make')

vim.fn.writefile({
  [[path := r"C:\temp\" // raw]],
  [[payload := b"a\"//b" // bytes]],
  [[msg := "hello // world"]],
  [[letter := b'\n']],
  'numbers := [1_000, 0x_FF, 0o17, 0b101]',
  'ratio := 1.5e-9',
  'p := Point(x: 1, ..zero)',
  'z := Zero[Point]()',
  'zero := 0',
}, dir .. '/standalone.mk')
open(dir .. '/standalone.mk', 'make')
vim.cmd('set ft=mk')
expect('path :=', [[r"C:\temp\"]], 'mkRawString')
expect('path :=', '// raw', 'mkComment')
expect('payload :=', [[b"a\"//b"]], 'mkString')
expect('payload :=', '// bytes', 'mkComment')
expect('msg :=', '"hello // world"', 'mkString')
expect('letter :=', [[b'\n']], 'mkCharacter')
for _, n in ipairs({ '1_000', '0x_FF', '0o17', '0b101' }) do
  expect('numbers :=', n, 'mkNumber')
end
expect('ratio :=', '1.5e-9', 'mkFloat')
expect('p := Point', '..zero', 'mkKeyword')
expect('z := Zero', 'Zero', 'mkBuiltin')
expect('zero := 0', 'zero', '')

vim.fn.writefile({ 'export const Package = pkg.Package(name: "example")' }, dir .. '/pkg.mk')
open(dir .. '/new.mk', 'mk')
print('Neovim Mk highlighting OK')
