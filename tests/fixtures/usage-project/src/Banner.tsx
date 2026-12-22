import { BANNER, IMAGES as IMG, PAGE_SIZE } from "./constants";
import { TOP_BANNER } from "./assets";
import * as C from "./constants";

export function Banner(props: { kind: keyof typeof IMG }) {
  const { hero, avatar: face } = IMG;
  const dynamic = IMG[props.kind];
  return (
    <div style={{ backgroundImage: `url(${BANNER})` }}>
      <img src={IMG.hero} />
      <img src={IMG.logo} />
      <img src={hero} />
      <img src={face} />
      <img src={TOP_BANNER} />
      <img src={C.ICON_ID} />
      <img src={dynamic} />
      <span>{PAGE_SIZE}</span>
    </div>
  );
}
