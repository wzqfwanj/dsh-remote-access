const fs=require("fs");
const A="C:/Users/26876/AppData/Local/Programs/DeepSeek Harness/resources/app.asar";
const st=fs.statSync(A); console.log("size", st.size);
const b=Buffer.alloc(32); const fd=fs.openSync(A,"r"); fs.readSync(fd,b,0,32,0);
console.log("bytes", b.toString("hex"));
for (const off of [0,4,8,12]) console.log("u32@"+off, b.readUInt32LE(off));
// try parse at 8 and 12
for (const off of [8,12]) {
  const hs=b.readUInt32LE(off-4)||b.readUInt32LE(off-8);
  console.log("candidate header at",off,"len",hs);
}
fs.closeSync(fd);