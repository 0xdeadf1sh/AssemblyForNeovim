# AssemblyForNeovim

1. Shows the assembly for C, C++ and Rust code in a floating window.

<https://github.com/user-attachments/assets/737170fb-f232-40c9-929a-52081067274d>

2. Automatically re-orders structs to minimize waste.


https://github.com/user-attachments/assets/f5f302b9-8973-419b-813b-24eaaaa8f1f3


## Install

lazy.nvim:

```lua
{
 "0xdeadf1sh/AssemblyForNeovim",
 config = function()
  require("asm").setup()
 end,
}
```

## Use

- `<leader>a` in normal mode: function under the cursor
- `<leader>a` in visual mode, or `:'<,'>Asm`: selected lines
- The shortcut key can be changed by passing a new key value: `require("asm").setup({ key = "<leader>A" })`.
- In the window: `+`/`-` change `-O` level, `R` reruns, `q` closes
- `:SSort` inside a C/C++ struct reorders its fields by alignment to remove padding; `:'<,'>SSort` reorders only the selected fields. Sizes come from the compiler. Positional initializers (`{1, 2.0, 'c'}`) are not updated.

Needs `cc`/`c++` or `rustc`/`cargo` on `PATH`. Uses `compile_commands.json` if it finds one.
