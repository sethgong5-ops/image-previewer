import ICONS, { LIST, BY_NAME } from "./icons";
import { BANNER } from "@/constants";
import { LOGO } from "./brand/a";
const C2 = require("./constants");

const LOCAL = "http://127.0.0.1:PORT/coupon.png";

export function Gallery({ name }: { name: string }) {
  const all = Object.values(ICONS).map((src) => <img src={src} />);
  return (
    <ul>
      <li>{ICONS[name]}</li>
      <li>{ICONS.cart}</li>
      <li>{LIST[1]}</li>
      <li>{LIST.map((x) => x)}</li>
      <li>{BY_NAME.get("avatar")}</li>
      <li>{BANNER}</li>
      <li>{LOGO}</li>
      <li>{LOCAL}</li>
      <li>{C2.BANNER}</li>
      <li>Don't show {name}, and "BANNER" is only a word</li>
    </ul>
  );
}
