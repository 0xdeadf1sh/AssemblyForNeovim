local M = {}

local ts = vim.treesitter
local api = vim.api

local PROBE = "asm_nvim_unpad_probe"

local function fail(msg)
	vim.notify("asm: " .. msg, vim.log.levels.WARN)
end

local function is_struct(n)
	local t = n:type()
	return (t == "struct_specifier" or t == "class_specifier") and n:field("body")[1] ~= nil
end

local function find_struct(buf, row, col)
	local ok, node = pcall(ts.get_node, { bufnr = buf, pos = { row, col } })
	if not ok then
		return nil
	end
	while node do
		if is_struct(node) then
			return node
		end
		local ty = node:field("type")[1]
		if ty and is_struct(ty) then
			return ty
		end
		node = node:parent()
	end
end

local function type_name(st, buf, cpp)
	local name, typedef = st:field("name")[1], false
	if not name then
		local p = st:parent()
		if p and p:type() == "type_definition" then
			for _, d in ipairs(p:field("declarator")) do
				if d:type() == "type_identifier" then
					name, typedef = d, true
					break
				end
			end
		end
		if not name then
			return nil, "struct has no name to probe"
		end
	end

	local parts = { ts.get_node_text(name, buf) }
	local p = st:parent()
	while p do
		local t = p:type()
		if t == "function_definition" or t == "compound_statement" or t == "template_declaration" then
			return nil, "local or templated struct"
		end
		if cpp and (t == "namespace_definition" or t == "struct_specifier" or t == "class_specifier") then
			local n = p:field("name")[1]
			if n then
				table.insert(parts, 1, ts.get_node_text(n, buf))
			elseif t ~= "namespace_definition" then
				return nil, "struct nested in an anonymous struct"
			end
		end
		p = p:parent()
	end

	if cpp then
		return "::" .. table.concat(parts, "::")
	end
	return (typedef and "" or "struct ") .. parts[1]
end

local function ident(node)
	if node:type() == "field_identifier" then
		return node
	end
	for c in node:iter_children() do
		local r = c:named() and ident(c)
		if r then
			return r
		end
	end
end

local function check(f, buf)
	local at = (" at line %d"):format(f:start() + 1)
	local decls = f:field("declarator")
	if #decls == 0 then
		return nil, "anonymous member" .. at
	end
	for c in f:iter_children() do
		local t = c:type()
		if t == "bitfield_clause" then
			return nil, "bitfield" .. at
		end
		if t == "storage_class_specifier" and ts.get_node_text(c, buf) ~= "mutable" then
			return nil, "static member" .. at
		end
	end
	local names = {}
	for _, d in ipairs(decls) do
		local inner = d:type() == "function_declarator" and d:field("declarator")[1]
		if inner and inner:type() ~= "parenthesized_declarator" then
			return nil, "method" .. at
		end
		local id = ident(d)
		if not id then
			return nil, "unnamed declarator" .. at
		end
		names[#names + 1] = ts.get_node_text(id, buf)
	end
	return names, decls
end

local function collect(st, buf)
	local body = st:field("body")[1]
	if body:has_error() then
		return nil, "syntax error in struct"
	end
	local open_row = body:start()
	local close_row = body:end_()
	local groups, pending, last, prev_field = {}, {}, open_row, false

	for c in body:iter_children() do
		if c:named() then
			local t = c:type()
			local sr, sc, er, ec = c:range()
			if t == "comment" then
				if prev_field and sr == last then
					groups[#groups].er = er
					last = er
				elseif sr > open_row then
					pending[#pending + 1] = { sr = sr, er = er }
				end
				prev_field = false
			elseif t == "field_declaration" then
				local names, decls = check(c, buf)
				if not names then
					return nil, decls
				end
				local start = sr
				for i = #pending, 1, -1 do
					if pending[i].er < start - 1 then
						break
					end
					start = pending[i].sr
				end
				pending = {}
				if start <= last or er >= close_row then
					return nil, ("member at line %d must be on its own line"):format(sr + 1)
				end
				local d1 = decls[1]
				groups[#groups + 1] = {
					sr = start,
					er = er,
					fsr = sr,
					fer = er,
					sc = sc,
					ec = ec,
					node = c,
					names = names,
					decls = decls,
					flex = #decls == 1 and d1:type() == "array_declarator" and not d1:field("size")[1],
				}
				last, prev_field = er, true
			else
				return nil, ("can't reorder around %s at line %d"):format(t, sr + 1)
			end
		end
	end
	return groups, open_row, close_row
end

local function units_of(g, buf)
	local lines = api.nvim_buf_get_lines(buf, g.sr, g.er + 1, false)
	if #g.names == 1 then
		return { { lines = lines, name = g.names[1], flex = g.flex } }
	end
	if g.fsr ~= g.fer or g.er ~= g.fer then
		return nil, ("split the declaration at line %d by hand first"):format(g.fsr + 1)
	end

	local seps = {}
	for c in g.node:iter_children() do
		if c:type() == "," or c:type() == ";" then
			seps[#seps + 1] = select(2, c:start())
		end
	end
	if #seps < #g.names then
		return nil, ("can't split the declaration at line %d"):format(g.fsr + 1)
	end

	local row = lines[#lines]
	local lead = vim.list_slice(lines, 1, #lines - 1)
	local d1 = select(2, g.decls[1]:start())
	local indent, prefix, tail = row:sub(1, g.sc), row:sub(g.sc + 1, d1), row:sub(g.ec + 1)
	local out, from = {}, d1
	for i, name in ipairs(g.names) do
		local l = indent .. prefix .. vim.trim(row:sub(from + 1, seps[i])) .. ";"
		out[i] = { name = name, lines = i == 1 and vim.list_extend(lead, { l .. tail }) or { l } }
		from = seps[i] + 1
	end
	return out
end

local function parse(asm, n)
	local vals, on = {}, false
	for _, l in ipairs(vim.split(asm, "\n")) do
		if #vals >= n then
			break
		end
		if l:match('^"?[%w_.$]*' .. PROBE .. '"?:') then
			on = true
		elseif on then
			local d, v = l:match("^%s*%.(%w+)%s+(%d+)")
			if d == "zero" then
				for _ = 1, math.floor(tonumber(v) / 4) do
					vals[#vals + 1] = 0
				end
			elseif d == "long" or d == "word" or d == "4byte" or d == "int" then
				vals[#vals + 1] = tonumber(v)
			end
		end
	end
	return vals
end

local function probe(buf, path, ft, tname, names, cb)
	local function acc(m)
		return ("((%s*)0)->%s"):format(tname, m)
	end
	-- expression __alignof__ gives the in-struct alignment (packed, aligned, i386 double)
	local vals = { ("sizeof(%s)"):format(tname), ("__alignof__(%s)"):format(tname) }
	for _, m in ipairs(names) do
		vals[#vals + 1] = ("__alignof__(%s)"):format(acc(m))
		vals[#vals + 1] = ("sizeof(%s)"):format(acc(m))
	end

	local src = api.nvim_buf_get_lines(buf, 0, -1, false)
	src[#src + 1] = ("static const unsigned %s[] __attribute__((used)) = { %s };"):format(
		PROBE,
		table.concat(vals, ", ")
	)
	local tmp = vim.fn.tempname() .. (ft == "cpp" and ".cpp" or ".c")
	vim.fn.writefile(src, tmp)

	local argv, cwd = require("asm")._cc_base(path, ft)
	cwd = cwd or vim.fs.dirname(path)
	local want, hit = vim.fs.normalize(path), nil
	for i, a in ipairs(argv) do
		if i > 1 and not vim.startswith(a, "-") then
			local abs = vim.startswith(a, "/") and a or (cwd .. "/" .. a)
			if vim.fs.normalize(abs) == want then
				hit = i
				break
			end
		end
	end
	if not hit then
		os.remove(tmp)
		return cb(nil, "source file not found in its compile command")
	end
	argv[hit] = tmp
	table.insert(argv, hit, ft == "cpp" and "c++" or "c")
	table.insert(argv, hit, "-x")
	argv = vim.tbl_filter(function(a)
		return not a:match("^%-flto")
	end, argv)
	vim.list_extend(argv, { "-iquote", vim.fs.dirname(path), "-S", "-O0", "-o", "-" })

	local ok, err = pcall(vim.system, argv, { cwd = cwd, text = true }, function(res)
		os.remove(tmp)
		vim.schedule(function()
			if res.code ~= 0 then
				return cb(nil, "probe failed:\n" .. vim.trim(res.stderr or ""))
			end
			local v = parse(res.stdout or "", #vals)
			if #v ~= #vals then
				return cb(nil, "couldn't read probe values from the asm")
			end
			cb(v)
		end)
	end)
	if not ok then
		os.remove(tmp)
		cb(nil, tostring(err))
	end
end

function M.run(l1, l2)
	local buf = api.nvim_get_current_buf()
	local ft = vim.bo[buf].filetype
	if ft ~= "c" and ft ~= "cpp" then
		return fail("SSort supports C and C++ only")
	end
	local path = api.nvim_buf_get_name(buf)
	if path == "" then
		return fail("buffer has no file name")
	end
	local ok, parser = pcall(ts.get_parser, buf)
	if not ok or not parser then
		return fail("no treesitter parser for " .. ft)
	end
	parser:parse()

	local row, col
	if l1 then
		row, col = l1 - 1, #vim.fn.getline(l1):match("^%s*")
	else
		local c = api.nvim_win_get_cursor(0)
		row, col = c[1] - 1, c[2]
	end

	local st = find_struct(buf, row, col)
	if not st then
		return fail("cursor is not in a struct")
	end
	if st:type() == "class_specifier" then
		return fail("class members are private by default; use struct")
	end
	for c in st:iter_children() do
		if c:type() == "base_class_clause" then
			return fail("struct has base classes")
		end
	end

	local tname, err = type_name(st, buf, ft == "cpp")
	if not tname then
		return fail(err)
	end
	local groups, open_row, close_row = collect(st, buf)
	if not groups then
		return fail(open_row)
	end

	local units, seq, r = {}, {}, open_row + 1
	for _, g in ipairs(groups) do
		local us, e = units_of(g, buf)
		if not us then
			return fail(e)
		end
		if g.sr > r then
			seq[#seq + 1] = api.nvim_buf_get_lines(buf, r, g.sr, false)
		end
		local in_range = not l1 or (g.sr + 1 >= l1 and g.er + 1 <= l2)
		for _, u in ipairs(us) do
			u.idx = #units + 1
			u.move = in_range and not u.flex
			units[#units + 1] = u
			seq[#seq + 1] = true
		end
		r = g.er + 1
	end
	if r < close_row then
		seq[#seq + 1] = api.nvim_buf_get_lines(buf, r, close_row, false)
	end

	local fixed, movable = {}, 0
	for _, u in ipairs(units) do
		if not u.flex then
			fixed[#fixed + 1] = u
		end
		movable = movable + (u.move and 1 or 0)
	end
	if movable < 2 then
		return fail("fewer than two members to reorder")
	end

	local tick = vim.b[buf].changedtick
	local names = vim.tbl_map(function(u)
		return u.name
	end, fixed)

	probe(buf, path, ft, tname, names, function(v, e)
		if not v then
			return fail(e)
		end
		if not api.nvim_buf_is_valid(buf) or vim.b[buf].changedtick ~= tick then
			return fail("buffer changed during probe")
		end

		local size, align = v[1], v[2]
		for i, u in ipairs(fixed) do
			u.align, u.size = v[2 * i + 1], v[2 * i + 2]
		end
		local function layout(list)
			local off, holes = 0, 0
			for _, u in ipairs(list) do
				if not u.flex then
					local at = math.ceil(off / u.align) * u.align
					holes = holes + at - off
					off = at + u.size
				end
			end
			return math.ceil(off / align) * align, holes
		end
		local old, old_holes = layout(units)
		if old ~= size then
			return fail(("can't model the layout of %s (%d bytes)"):format(tname, size))
		end

		local sorted = vim.tbl_filter(function(u)
			return u.move
		end, units)
		table.sort(sorted, function(a, b)
			if a.align ~= b.align then
				return a.align > b.align
			end
			return a.idx < b.idx
		end)
		local order, k = {}, 0
		for _, u in ipairs(units) do
			if u.move then
				k = k + 1
				order[#order + 1] = sorted[k]
			else
				order[#order + 1] = u
			end
		end

		local new, new_holes = layout(order)
		if new >= size and new_holes >= old_holes then
			return vim.notify(("asm: %s is already minimal at %d bytes"):format(tname, size))
		end

		local out, n = {}, 0
		for _, s in ipairs(seq) do
			if s == true then
				n = n + 1
				vim.list_extend(out, order[n].lines)
			else
				vim.list_extend(out, s)
			end
		end
		api.nvim_buf_set_lines(buf, open_row + 1, close_row, false, out)
		local msg = ("asm: %s %d → %d bytes"):format(tname, size, new)
		if new == size then
			msg = msg .. (", %d B hole moved to tail"):format(old_holes - new_holes)
		end
		vim.notify(msg)
	end)
end

return M
