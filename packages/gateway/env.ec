{:name "gateway"
 :paths ["src"]
 :deps {ec {:local/root "../ec"}
        auth {:local/root "../auth"}
        compiler {:local/root "../compiler"}}
 :install {:standard ["gateway" "gateway.ec"]}}
