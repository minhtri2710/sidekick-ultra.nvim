// Stub agent for the Windows diagnosis: sets a title, says it is ready, then echoes every line as "got: <line>".
const name = process.argv[2] || "stub";
process.stdout.write(`\x1b]0;${name === "claude" ? "✳ sku-stub" : "sku-stub"}\x07`);
console.log(`SKU-STUB ${name} ready`);
require("readline")
  .createInterface({ input: process.stdin })
  .on("line", (line) => console.log("got: " + line));
