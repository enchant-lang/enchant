{
  name = "Orbit";
  packages = [ "jq" "ripgrep" ];
  services.web = { command = "exec /bin/busybox httpd -f -p 127.0.0.1:9000 -h /work/public"; port = 9000; path = "/cgi-bin/index.cgi"; };
  command = "jq -r .name app.json && rg --version | head -1";
}
