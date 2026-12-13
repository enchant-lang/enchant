#!/bin/sh
printf 'Content-Type: text/html; charset=utf-8\r\n\r\n'
cat <<'HTML'
<style>
body{box-sizing:border-box;min-height:100vh;margin:0;padding:36px 42px;font:16px system-ui;background:radial-gradient(ellipse 320px 250px at 85% 95%,#8176ff 0%,#5243c8 50%,transparent 51%),linear-gradient(115deg,#191c40,#393583);color:white}
small{letter-spacing:3px;color:#cbcaff;font-weight:600}
h1{font-size:46px;margin:12px 0 0;letter-spacing:-2px}
p{border-left:3px solid #b4ffdc;padding:4px 12px;font-size:20px}
</style><small>PROJECT PREVIEW</small>
HTML
cd /work || exit 1
jq -r '"<h1>" + (.name|@html) + "</h1>Version " + (.version|tostring)' app.json
if test -f note.txt; then jq -Rs '"<p>Note · " + @html + "</p>"' note.txt | jq -r .; fi
