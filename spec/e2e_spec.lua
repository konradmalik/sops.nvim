local sops = require("sops")
local utils = require("test.utils")

local secret = "s3cr3t"
local fixture = { "foo: bar", "password: " .. secret }

---Collected `vim.notify` messages, to assert on and keep busted output clean.
local notifications = {}

---@param pattern string
---@return boolean
local function notified(pattern)
    return vim.iter(notifications):any(function(msg) return msg:find(pattern) ~= nil end)
end

---@param pattern string
---@return string[]
local function notifications_matching(pattern)
    return vim.tbl_filter(function(msg) return msg:find(pattern) ~= nil end, notifications)
end

if not utils.can_run_sops() then
    describe("with a real sops", function()
        pending("needs the sops and age-keygen binaries", function() end)
    end)
    return
end

describe("with a real sops", function()
    local dir, encrypted
    local notify = vim.notify

    setup(function()
        dofile("plugin/sops.lua")
        ---@diagnostic disable-next-line: duplicate-set-field
        vim.notify = function(msg) table.insert(notifications, msg) end
    end)

    teardown(function() vim.notify = notify end)

    before_each(function()
        notifications = {}
        dir = utils.prepare_dir()
        encrypted = utils.create_encrypted(dir, "secrets.yaml", fixture)

        -- the toggle is global, start encrypted
        if sops.is_plaintext() then sops.toggle() end
    end)

    after_each(function()
        utils.close_all_buffers()
        utils.clear_dir(dir)
    end)

    it("detects an encrypted file and shows it encrypted", function()
        local bufnr = utils.open(encrypted)

        assert.is_true(vim.b[bufnr].sops)
        assert.is_false(vim.b[bufnr].sops_plaintext)
        assert.matches("ENC%[AES256_GCM", utils.get_buf_lines(bufnr)[1])
    end)

    it("leaves a file that is not encrypted alone", function()
        local plain = vim.fs.joinpath(dir, "plain.yaml")
        vim.fn.writefile({ "foo: bar" }, plain)

        assert.is_nil(vim.b[utils.open(plain)].sops)
    end)

    it("keeps swap and undo files off, so nothing decrypted can reach the disk", function()
        local bufnr = utils.open(encrypted)

        assert.is_false(vim.bo[bufnr].swapfile)
        assert.is_false(vim.bo[bufnr].undofile)
    end)

    it("shows the plaintext in the same buffer and window when toggled", function()
        local bufnr = utils.open(encrypted)
        local windows = #vim.api.nvim_list_wins()

        sops.toggle()

        assert.are.same({}, notifications_matching("cannot"))
        assert.are.same(fixture, utils.get_buf_lines(bufnr))
        assert.is_true(vim.b[bufnr].sops_plaintext)
        assert.is_false(vim.bo[bufnr].modified)
        assert.are.equal(bufnr, vim.api.nvim_get_current_buf())
        assert.are.equal(windows, #vim.api.nvim_list_wins())

        sops.toggle()

        assert.matches("ENC%[AES256_GCM", utils.get_buf_lines(bufnr)[1])
        assert.is_false(vim.b[bufnr].sops_plaintext)
    end)

    it("toggles every open file at once, not just the current one", function()
        local other = utils.create_encrypted(dir, "other.yaml", { "token: abc" })
        local first, second = utils.open(encrypted), utils.open(other)

        sops.toggle()

        assert.are.same(fixture, utils.get_buf_lines(first))
        assert.are.same({ "token: abc" }, utils.get_buf_lines(second))
    end)

    it("encrypts the buffer back into the file on write", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: changed" })

        vim.cmd.write()

        assert.is_false(vim.bo[bufnr].modified)
        assert.is_not.matches(secret, utils.read(encrypted))
        assert.are.same({ "foo: changed", "password: " .. secret }, utils.decrypt(encrypted))
    end)

    it("ignores the user's SOPS_EDITOR on write", function()
        vim.env.SOPS_EDITOR = "false"
        finally(function() vim.env.SOPS_EDITOR = nil end)
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: changed" })

        vim.cmd.write()

        assert.is_false(vim.bo[bufnr].modified)
        assert.are.same({ "foo: changed", "password: " .. secret }, utils.decrypt(encrypted))
    end)

    it("only rewrites the values that changed", function()
        local bufnr = utils.open(encrypted)
        local untouched = vim.fn.split(utils.read(encrypted), "\n")[2]
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: changed" })

        vim.cmd.write()

        assert.are.equal(untouched, vim.fn.split(utils.read(encrypted), "\n")[2])
    end)

    it("refuses to write a buffer whose contents are not encrypted", function()
        local bufnr = utils.open(encrypted)
        local before = utils.read(encrypted)
        -- the plaintext flag is wrong
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)
        vim.b[bufnr].sops_plaintext = false

        pcall(vim.cmd.write)

        assert.are.equal(before, utils.read(encrypted))
        assert.is_true(vim.bo[bufnr].modified)
        assert.is_true(notified("does not look encrypted"))
    end)

    it("writes the plaintext to another file as shown", function()
        local elsewhere = vim.fs.joinpath(dir, "elsewhere.yaml")
        local bufnr = utils.open(encrypted)
        sops.toggle()
        local before = utils.read(encrypted)

        vim.cmd("write " .. elsewhere)

        assert.are.same(fixture, vim.fn.readfile(elsewhere))
        assert.are.equal(before, utils.read(encrypted))
        assert.are.equal(encrypted, vim.api.nvim_buf_get_name(bufnr))
    end)

    it("does not overwrite another file without :w!", function()
        local elsewhere = vim.fs.joinpath(dir, "elsewhere.yaml")
        vim.fn.writefile({ "existing: line" }, elsewhere)
        utils.open(encrypted)

        assert.has_error(function() vim.cmd("write " .. elsewhere) end)
        assert.are.same({ "existing: line" }, vim.fn.readfile(elsewhere))

        vim.cmd("write! " .. elsewhere)
        assert.are.equal(utils.read(encrypted), utils.read(elsewhere))
    end)

    it("leaves buffers with unsaved changes as they are", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: unsaved" })

        sops.toggle()

        assert.are.same({ "foo: unsaved", "password: " .. secret }, utils.get_buf_lines(bufnr))
        assert.is_true(vim.b[bufnr].sops_plaintext)
        assert.is_true(notified("unsaved changes"))
    end)

    it("keeps showing the plaintext after a write", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: changed" })
        vim.cmd.write()

        vim.wait(1100)
        vim.cmd.checktime()

        assert.are.same({ "foo: changed", "password: " .. secret }, utils.get_buf_lines(bufnr))
        assert.is_true(vim.b[bufnr].sops_plaintext)
    end)

    it("does not mistake its own write for a change on disk", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        local changed = false
        local id = vim.api.nvim_create_autocmd("FileChangedShell", {
            callback = function() changed = true end,
        })
        vim.wait(1100)
        vim.cmd.write()
        -- unsaved changes, or a stale timestamp would just reload silently
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: unsaved" })

        vim.cmd.checktime()
        vim.api.nvim_del_autocmd(id)

        assert.is_false(changed)
    end)

    it("shows what another program wrote to the file", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.wait(1100)
        utils.edit_externally(encrypted, secret, "rotated")

        vim.cmd.checktime()

        assert.are.same({ "foo: bar", "password: rotated" }, utils.get_buf_lines(bufnr))
        assert.is_true(vim.b[bufnr].sops_plaintext)
    end)

    it("refuses to overwrite a file that changed on disk", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: changed" })
        utils.edit_externally(encrypted, secret, "rotated")

        pcall(vim.cmd.write)

        assert.are.same({ "foo: bar", "password: rotated" }, utils.decrypt(encrypted))
        assert.is_true(vim.bo[bufnr].modified)
        assert.is_true(notified("changed on disk"))

        vim.cmd("write!")

        assert.are.same({ "foo: changed", "password: " .. secret }, utils.decrypt(encrypted))
        assert.is_false(vim.bo[bufnr].modified)
    end)

    describe("without the key", function()
        local bufnr
        before_each(function()
            bufnr = utils.open(encrypted)
            sops.toggle()
            vim.env.SOPS_AGE_KEY_FILE = "/nonexistent"
        end)

        it("can write the ciphertext of a file opened in plaintext mode", function()
            vim.cmd.bwipeout()
            bufnr = utils.open(encrypted)
            assert.is_true(notified("cannot decrypt"))
            vim.bo[bufnr].modified = true

            vim.cmd.write()

            assert.is_false(notified("changed on disk"))
            assert.is_false(vim.bo[bufnr].modified)
        end)

        it("can write the ciphertext after a reload", function()
            vim.fn.writefile(vim.fn.readfile(encrypted), encrypted)
            vim.cmd("edit!")
            vim.bo[bufnr].filetype = "yaml"
            assert.is_true(notified("cannot decrypt"))
            vim.bo[bufnr].modified = true

            vim.cmd.write()

            assert.is_false(notified("changed on disk"))
            assert.is_false(vim.bo[bufnr].modified)
        end)

        it("still notices a change on disk when only the filetype is set again", function()
            local lines = vim.fn.readfile(encrypted)
            table.insert(lines, "# changed")
            vim.fn.writefile(lines, encrypted)
            vim.bo[bufnr].filetype = "yaml"
            vim.bo[bufnr].modified = true

            pcall(vim.cmd.write)

            assert.is_true(notified("changed on disk"))
            assert.are.same(lines, vim.fn.readfile(encrypted))
        end)
    end)

    it("writes once after the buffer was deleted and opened again", function()
        utils.open(encrypted)
        vim.cmd.bdelete()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: changed" })

        vim.cmd.write()

        assert.are.same({}, notifications_matching("cannot"))
        assert.are.same({ "foo: changed", "password: " .. secret }, utils.decrypt(encrypted))
    end)

    it("keeps unsaved changes when the filetype is set again", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: unsaved" })

        vim.bo[bufnr].filetype = "json"

        assert.are.same({ "foo: unsaved", "password: " .. secret }, utils.get_buf_lines(bufnr))
        assert.is_true(vim.bo[bufnr].modified)
    end)

    it("knows the buffer holds ciphertext when a reload cannot be decrypted", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()
        local key = vim.env.SOPS_AGE_KEY_FILE
        vim.env.SOPS_AGE_KEY_FILE = nil

        vim.cmd("edit!")
        vim.bo[bufnr].filetype = "json"
        vim.env.SOPS_AGE_KEY_FILE = key

        assert.matches("ENC%[AES256_GCM", utils.get_buf_lines(bufnr)[1])
        assert.is_false(vim.b[bufnr].sops_plaintext)
        assert.is_true(notified("cannot decrypt"))
    end)

    it("writes a buffer without changes without complaining", function()
        local bufnr = utils.open(encrypted)
        sops.toggle()

        vim.cmd.write()

        assert.are.same({}, notifications_matching("cannot"))
        assert.is_false(vim.bo[bufnr].modified)
        assert.are.same(fixture, utils.decrypt(encrypted))
    end)

    it("writes part of the buffer elsewhere as shown", function()
        local part = vim.fs.joinpath(dir, "part.yaml")
        local bufnr = utils.open(encrypted)
        sops.toggle()

        vim.cmd("1,2write " .. part)
        vim.cmd("1write >> " .. part)

        local lines = utils.get_buf_lines(bufnr)
        assert.are.same({ lines[1], lines[2], lines[1] }, vim.fn.readfile(part))
    end)

    it("lets formatters run before encrypting, but not on ciphertext", function()
        local formatted = 0
        local id = vim.api.nvim_create_autocmd("BufWritePre", {
            pattern = "*",
            callback = function(args)
                formatted = formatted + 1
                vim.api.nvim_buf_set_lines(args.buf, 0, 1, false, { "foo: formatted" })
            end,
        })
        local bufnr = utils.open(encrypted)
        vim.bo[bufnr].modified = true

        vim.cmd.write()
        sops.toggle()
        vim.cmd.write()
        vim.api.nvim_del_autocmd(id)

        assert.are.equal(1, formatted)
        assert.are.same({ "foo: formatted", "password: " .. secret }, utils.decrypt(encrypted))
        assert.is_false(vim.bo[bufnr].modified)
    end)

    it("saves an encrypted copy with :saveas", function()
        local copy = vim.fs.joinpath(dir, "copy.yaml")
        local bufnr = utils.open(encrypted)
        sops.toggle()

        vim.cmd.saveas(copy)

        assert.are.same({}, notifications_matching("cannot"))
        assert.are.equal(copy, vim.api.nvim_buf_get_name(bufnr))
        assert.is_not.matches(secret, utils.read(copy))
        assert.are.same(fixture, utils.decrypt(copy))
    end)

    it("writes a copy of the ciphertext to another file", function()
        local elsewhere = vim.fs.joinpath(dir, "elsewhere.yaml")
        local bufnr = utils.open(encrypted)

        vim.cmd("write " .. elsewhere)

        assert.are.equal(utils.read(encrypted), utils.read(elsewhere))
        assert.are.same(fixture, utils.decrypt(elsewhere))
        assert.are.equal(encrypted, vim.api.nvim_buf_get_name(bufnr))
    end)

    describe(":SopsEncrypt", function()
        local plain

        -- .sops.yaml is found from the file, not the working directory
        before_each(function()
            plain = vim.fs.joinpath(dir, "plain.yaml")
            vim.fn.writefile({ "foo: bar" }, plain)
        end)

        it("encrypts the buffer, unsaved changes included, into its file", function()
            local bufnr = utils.open(plain)
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)

            vim.cmd.SopsEncrypt()

            assert.are.same({}, notifications_matching("cannot"))
            assert.is_not.matches(secret, utils.read(plain))
            assert.are.same(fixture, utils.decrypt(plain))
            assert.is_true(vim.b[bufnr].sops)
            assert.is_false(vim.bo[bufnr].modified)
            assert.is_false(vim.bo[bufnr].swapfile)
            assert.matches("ENC%[AES256_GCM", utils.get_buf_lines(bufnr)[1])
        end)

        it("shows the plaintext again when the toggle is on", function()
            sops.toggle()
            local bufnr = utils.open(plain)
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)

            vim.cmd.SopsEncrypt()

            assert.are.same(fixture, utils.get_buf_lines(bufnr))
            assert.is_true(vim.b[bufnr].sops_plaintext)
            assert.is_not.matches(secret, utils.read(plain))
        end)

        it("writes through sops afterwards", function()
            local bufnr = utils.open(plain)
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)
            vim.cmd.SopsEncrypt()
            sops.toggle()
            vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: changed" })

            vim.cmd.write()

            assert.are.same({ "foo: changed", "password: " .. secret }, utils.decrypt(plain))
        end)

        it("leaves an encrypted buffer alone", function()
            local before = utils.read(encrypted)
            utils.open(encrypted)

            vim.cmd.SopsEncrypt()

            assert.are.equal(before, utils.read(encrypted))
            assert.is_true(notified("already encrypted"))
        end)

        it("creates a file that does not exist yet", function()
            local new = vim.fs.joinpath(dir, "new.yaml")
            local bufnr = utils.open(new)
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)

            vim.cmd.SopsEncrypt()

            assert.are.same(fixture, utils.decrypt(new))
            assert.is_true(vim.b[bufnr].sops)
        end)

        it("asks for a name for a buffer without one", function()
            vim.cmd.enew()
            local bufnr = vim.api.nvim_get_current_buf()
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)

            vim.cmd.SopsEncrypt()

            assert.is_true(notified("give the buffer a name"))
            assert.are.same(fixture, utils.get_buf_lines(bufnr))
            assert.is_nil(vim.b[bufnr].sops)
        end)

        it("encrypts into the given file and renames the buffer", function()
            local named = vim.fs.joinpath(dir, "my named.yaml")
            vim.cmd.enew()
            local bufnr = vim.api.nvim_get_current_buf()
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)

            vim.cmd("SopsEncrypt " .. vim.fn.fnameescape(named))

            assert.are.same({}, notifications_matching("cannot"))
            assert.are.equal(named, vim.api.nvim_buf_get_name(bufnr))
            assert.are.same(fixture, utils.decrypt(named))
            assert.is_true(vim.b[bufnr].sops)
            assert.is_false(vim.bo[bufnr].modified)
        end)

        it("does not overwrite another existing file", function()
            vim.cmd.enew()
            local bufnr = vim.api.nvim_get_current_buf()
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)

            vim.cmd.SopsEncrypt(plain)

            assert.is_true(notified("exists"))
            assert.are.same({ "foo: bar" }, vim.fn.readfile(plain))
            assert.are.equal("", vim.api.nvim_buf_get_name(bufnr))
        end)

        it("keeps the plaintext when encryption fails", function()
            local bufnr = utils.open(plain)
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)
            vim.fn.delete(vim.fs.joinpath(dir, ".sops.yaml"))

            vim.cmd.SopsEncrypt()

            assert.is_true(notified("cannot encrypt"))
            assert.are.same(fixture, utils.get_buf_lines(bufnr))
            assert.are.same({ "foo: bar" }, vim.fn.readfile(plain))
            assert.is_nil(vim.b[bufnr].sops)
        end)

        it("does not mistake its own write for a change on disk", function()
            local bufnr = utils.open(plain)
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, fixture)
            local changed = false
            local id = vim.api.nvim_create_autocmd("FileChangedShell", {
                callback = function() changed = true end,
            })
            vim.wait(1100)
            vim.cmd.SopsEncrypt()
            -- unsaved changes, or a stale timestamp would just reload silently
            vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "foo: unsaved" })

            vim.cmd.checktime()
            vim.api.nvim_del_autocmd(id)

            assert.is_false(changed)
        end)
    end)
end)
