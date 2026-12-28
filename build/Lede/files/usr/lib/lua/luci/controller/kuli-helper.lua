module("luci.controller.kuli-helper", package.seeall)

function index()
    entry({"admin", "services", "kuli-helper"}, template("kuli-helper"), _("kuli云 助手"), 50).dependent = true
end
