import { IMAGES } from "../constants";

export function Banner() {
  const bannerBg = "http://127.0.0.1:PORT/bg.png";
  const promo = getImg("c0ffee-01");
  return <div style={{ backgroundImage: `url(${bannerBg})` }}>{promo}</div>;
}
