try {
  module.exports = require("./node.js");
} catch (error) {
  if (error?.code !== "ERR_REQUIRE_ESM") throw error;
  throw new Error(`require("libfx") needs Node.js 20.19, 22.12, or newer, which load ES modules with require(); this is Node.js ${process.versions.node}. Upgrade Node.js, or load libfx with import.`, { cause: error });
}
