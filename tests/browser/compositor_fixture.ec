(require 'ecwm.shell 'ecwm.render.shaders 'ecinit.bridge-ui)
(let [state {:width 1440 :height 900 :theme :night :workspace :all :control? true :copilot? true
             :shader-cfg ecwm.render.shaders/default-shader-cfg :focused 7 :order [7] :windows {7 {:id 7 :title "Notes"}}}]
  (println (ec.data.json/encode
             {:html (ecinit.bridge-ui/render-bridge-html (ec.data.json/encode {:vnc_port 6080}) "")
              :css (ecinit.bridge-ui/shell-stylesheet "/ecwm/ui.css")
              :frame (ecwm.shell/web-frame state)
              :flat (ecwm.shell/web-frame (assoc-in state [:shader-cfg :glass?] false))})))
