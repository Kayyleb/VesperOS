//! mod.rs
//!
//! Generated Chinese, Japanese, Thai and Korean text for the content benchmarks: common
//! words written by hand, most frequent first, then a long tail of made-up compounds.
//! Words are drawn with Zipf-Mandelbrot weights (1 / (rank + 2.7)), so the common
//! characters and pairs are about as crowded as in real prose. What real text has and this
//! doesn't: words that follow each other for a reason, names, topics that make a
//! document repeat its words, and a real tail (here, random compounds).
//!
//! Author: Kayyleb
//! Created: 2026-12-22
//! License: GPL-3.0-or-later

use std::collections::HashSet;
use unicode_normalization::char::is_combining_mark;

/// A small deterministic PRNG (splitmix64).
pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Rng {
        Rng(seed)
    }
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
    pub fn unit(&mut self) -> f64 {
        (self.next() >> 11) as f64 / (1u64 << 53) as f64
    }
}

/// Words in order of frequency, with the cumulative weights to draw them by.
pub struct Words {
    pub words: Vec<String>,
    pub cdf: Vec<f64>,
}

impl Words {
    fn new(words: Vec<String>) -> Words {
        let mut acc = 0.0;
        let cdf = (0..words.len())
            .map(|r| {
                acc += 1.0 / (r as f64 + 2.7);
                acc
            })
            .collect();
        Words { words, cdf }
    }
    pub fn pick(&self, rng: &mut Rng) -> &str {
        let x = rng.unit() * self.cdf[self.cdf.len() - 1];
        &self.words[self.cdf.partition_point(|&c| c < x).min(self.words.len() - 1)]
    }
}

/// Han characters by frequency in modern Chinese, roughly, most frequent first.
const HAN: &str = "的一是不了在人有我他这中大来上国个到说们为子和你地出道也时年得就那要下以生会自着去之过家学对可她里后小么心多天而能好都然没日于起还发成事只作当想看文无开手十用主行方又如前所本见经头面公同三已老从动两长知民样现分将外但身些与高意进把法此实回二理美点月明其种声全工己话儿者向情部正名定女问力机给等几很业最间新什打便位因重被走电四第门相次东政海口使教西再平真听世气信北少关并内加化由却代军产入先山五太水万市眼体别处总才场师书比住员九笑性通目华报立马命张活难神数件安表原车白应路期叫死常提感金何更反合放做系计或司利受光王果亲界及今京务制解各任至清物台象记边共风战干接它许八特觉望直服毛林题建南度统色字请交爱让认算论百吃义科怎元社术结六功指思非流每青管夫连远资队跟带花快条院变联言权往展该领传近留红治决周保达办运武半候七必城父强步完革深区即求品士转量空甚众技轻程告江语英基派满式李息写呢识极令黄德收脸钱党倒未持取设始版双历越史商千片容研像找友孩站广改议形委早房音火际则首单据导影失拿网香似斯专石若兵弟谁校读志飞观争究包组造落视济喜离虽坏兴切油组准叶送停约需照布青苏银钟终待药店急";

const ZH: &str = "的 是 了 在 我 一 不 有 他 和 就 都 也 我们 这 说 人 你 要 会 到 中 对 为 上 他们 没有 可以 自己 这个 与 从 时候 中国 现在 因为 所以 工作 问题 什么 已经 公司 知道 但是 进行 如果 时间 可能 通过 一个 需要 今天 学生 经济 发展 社会 生活 孩子 开始 其中 使用 城市 国家 老师 朋友 北京 上海 市场 管理 技术 方法 要求 情况 服务 文件 报告 会议 项目 合同 价格 电话 手机 电脑 网络 学校 医院 银行 天气 房子 汽车 飞机 旅行 音乐 电影 图书馆 办公室 大学生 互联网 说明书 有限公司 人民政府 计划 销售 客户 产品 质量 安全 教育 文化 历史 科学 研究 健康 环境 能源 设计 系统 数据 信息 安装 下载 保存 打印 发票 收入 费用 税务 保险 租金 押金 身份证 地址 姓名 日期 星期 早上 晚上 吃饭 喝茶 咖啡 水果 蔬菜 米饭 面条 家庭 父母 妈妈 爸爸 哥哥 妹妹";

const JA: &str = "の に は を た が で て と し れ さ ある いる も する から な こと として い や れる など なっ ない この ため その あっ よう また もの という あり まで られ なる へ か だ これ によって により おり より による ず なり られる において ば なかっ なく しかし について せ だっ その後 できる それ う ので なお のみ でき き つ における および いう さらに でも ら たり その他 に関する たち ます です ました ません でした ください します 日本 東京 会社 仕事 時間 今日 明日 昨日 会議 資料 予算 計画 報告書 学校 大学 先生 学生 電話 電車 駅 病院 銀行 天気 旅行 料理 野菜 果物 家族 子供 友達 映画 音楽 図書館 新聞 写真 設定 変更 保存 印刷 確認 連絡 契約 請求書 見積書 領収書 住所 名前 日付 水曜日 午前 午後 パソコン メール ファイル データ システム サービス プリンター ソフトウェア インターネット ダウンロード カレー コーヒー ホテル タクシー 東京都 京都 大阪 北海道 新しい 大きい 小さい 多い 少ない 使う 買う 読む 書く 話す 食べる 行く 来る 見る";

const TH: &str = "ที่ และ ใน การ เป็น ของ มี ได้ ไม่ ว่า จะ ให้ ไป มา ก็ กับ จาก นี้ คน แล้ว หรือ โดย อยู่ ความ ผู้ แต่ กัน เรา ต้อง ทำ วัน ปี ซึ่ง เมื่อ ถึง นั้น เขา อย่าง มาก ขึ้น ด้วย คือ ถ้า เพื่อ บ้าน น้ำ งาน เวลา เด็ก ประเทศ ประเทศไทย กรุงเทพ จังหวัด โรงเรียน มหาวิทยาลัย นักเรียน บริษัท รัฐบาล ประชุม รายงาน สัญญา เอกสาร โครงการ งบประมาณ ข้อมูล ระบบ คอมพิวเตอร์ โทรศัพท์ อินเทอร์เน็ต ราคา เงิน ธนาคาร โรงพยาบาล สุขภาพ อาหาร ข้าว ผัด ต้ม กาแฟ ผลไม้ ตลาด รถ รถไฟ เครื่องบิน เดินทาง ท่องเที่ยว เชียงใหม่ ภูเก็ต ทะเล ภูเขา อากาศ ฝน ร้อน หนาว ครอบครัว พ่อ แม่ ลูก พี่ น้อง เพื่อน หนังสือ อ่าน เขียน เรียน สอน ภาษา ภาษาไทย ภาษาอังกฤษ เพลง ภาพยนตร์ วันจันทร์ วันพุธ เดือน มกราคม เช้า เย็น ใหม่ เก่า ใหญ่ เล็ก ดี สวย ซื้อ ขาย จ่าย เช่า ค่าเช่า ใบเสร็จ ที่อยู่ ชื่อ บัตรประชาชน ติดตั้ง ดาวน์โหลด พิมพ์ บันทึก คณะกรรมการ เศรษฐกิจ สังคม วัฒนธรรม ประวัติศาสตร์ วิทยาศาสตร์";

const KO: &str = "이 있다 하다 그 것 수 등 우리 때 년 월 일 사람 말 한국 서울 회사 학교 대학교 학생 선생님 시간 오늘 내일 문제 생각 경우 정부 사회 경제 문화 역사 기술 개발 연구 사업 계획 보고서 회의 예산 계약 계약서 자료 정보 서비스 시스템 컴퓨터 인터넷 전화 휴대폰 병원 은행 가격 비용 보험 세금 주소 이름 날짜 아침 저녁 날씨 여행 비행기 기차 자동차 집 가족 어머니 아버지 아이 친구 음식 김치 고기 커피 과일 시장 영화 음악 사진 도서관 책 신문 교육 건강 환경 안전 관리 설치 저장 인쇄 확인 변경 사용 판매 고객 제품 초등학교 안내문 보증금 월세";
const KO_END: &str =
    "은 는 이 가 을 를 에 에서 의 로 도 과 와 만 까지 입니다 했다 하는 합니다 으로 부터 에게";

fn list(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_string).collect()
}

/// A character of `chars`, the first ones most often (weights 1 / (rank + 9)).
fn ranked(rng: &mut Rng, chars: &[char]) -> char {
    let n = chars.len() as f64;
    let r = 9.0 * ((n + 9.0) / 9.0).powf(rng.unit()) - 9.0;
    chars[(r as usize).min(chars.len() - 1)]
}

/// `first`, then words from `make` until there are `n` different ones.
fn grow(first: Vec<String>, n: usize, mut make: impl FnMut() -> String) -> Words {
    let mut seen: HashSet<String> = HashSet::new();
    let mut words: Vec<String> = first.into_iter().filter(|w| seen.insert(w.clone())).collect();
    while words.len() < n {
        let w = make();
        if seen.insert(w.clone()) {
            words.push(w);
        }
    }
    Words::new(words)
}

/// The frequent Han characters, then 3,000 others in a random order.
fn han(rng: &mut Rng) -> Vec<char> {
    let mut seen = HashSet::new();
    let mut all: Vec<char> = HAN.chars().filter(|c| seen.insert(*c)).collect();
    while all.len() < 3500 {
        if let Some(c) = char::from_u32(0x4E00 + rng.below(0x5200) as u32) {
            if seen.insert(c) {
                all.push(c);
            }
        }
    }
    all
}

pub fn chinese(rng: &mut Rng) -> Words {
    let han = han(rng);
    grow(list(ZH), 40_000, || {
        let n = [1, 2, 2, 2, 2, 2, 2, 3, 3, 4][rng.below(10)];
        (0..n).map(|_| ranked(rng, &han)).collect()
    })
}

pub fn japanese(rng: &mut Rng) -> Words {
    let han = han(rng);
    let kana: Vec<char> = "いんしかとうのてたにるはなをがこもまでりっらすれさきあくえおけつみめどだよせそろわちばやゆびほふぶむげぎひごへ".chars().collect();
    let kata: Vec<char> = "ンースルトイラリクアレドロシマテフタコジサニムメカキナグデオウパバプエッセミズチハソダモビボネノヤポ".chars().collect();
    grow(list(JA), 40_000, || match rng.below(10) {
        0..=1 => (0..3 + rng.below(4)).map(|_| ranked(rng, &kata)).collect(),
        2 => (0..2 + rng.below(3)).map(|_| ranked(rng, &kana)).collect(),
        3..=4 => {
            let mut w = ranked(rng, &han).to_string();
            w.extend((0..1 + rng.below(3)).map(|_| ranked(rng, &kana)));
            w
        }
        _ => {
            let n = [1, 2, 2, 2, 2, 3, 4][rng.below(7)];
            (0..n).map(|_| ranked(rng, &han)).collect()
        }
    })
}

pub fn thai(rng: &mut Rng) -> Words {
    let onset: Vec<char> = "กรนมสคทวลปดหชบพตยอจขงผซถศธภฟณฝ".chars().collect();
    let coda: Vec<char> = "นงรมกยดวบลต".chars().collect();
    let after = ["า", "ี", "ิ", "ั", "ื", "ุ", "ู", "ะ", "ำ", "็"];
    let before = ["เ", "แ", "ไ", "โ", "ใ"];
    let tone = ["", "", "", "", "่", "้"];
    grow(list(TH), 40_000, || {
        let mut w = String::new();
        for _ in 0..1 + rng.below(4) {
            let (c, t) = (ranked(rng, &onset), tone[rng.below(tone.len())]);
            match rng.below(4) {
                0 => w.extend([before[rng.below(before.len())], &c.to_string(), t]),
                1 => w.push(c),
                _ => {
                    let v = after[rng.below(after.len())];
                    // Vowels above and below come before the tone mark, others after it.
                    if matches!(v, "า" | "ะ" | "ำ") {
                        w.extend([&c.to_string(), t, v]);
                    } else {
                        w.extend([&c.to_string(), v, t]);
                    }
                }
            }
            if rng.below(3) > 0 {
                w.push(ranked(rng, &coda));
            }
        }
        w
    })
}

/// Korean words with an ending more often than not.
pub fn korean(rng: &mut Rng) -> Words {
    let common: Vec<char> = "이다는을의에고하지가한기도로사은리대정어자시인서아과일해나부원전주제보상구라적성수장관스경비동공신여연방개국화방조선모면안학생회용무중마실문세소요발우입내물계진치재위교치양당금통체터차민질타반심식름현설속분산결".chars().collect();
    let ends = list(KO_END);
    grow(list(KO), 60_000, || {
        let base = if rng.below(3) == 0 {
            let l = list(KO);
            l[rng.below(l.len())].clone()
        } else {
            (0..2 + rng.below(3)).map(|_| ranked(rng, &common)).collect()
        };
        if rng.below(3) == 0 {
            base
        } else {
            base + &ends[rng.below(ends.len())]
        }
    })
}

/// How much of `text`'s letters the 1, 10, 100 and 1,000 most frequent make up, in percent.
pub fn crowding(text: &str) -> [f64; 4] {
    let mut counts = std::collections::HashMap::new();
    for c in text.chars().filter(|c| c.is_alphanumeric()) {
        *counts.entry(c).or_insert(0u64) += 1;
    }
    let mut n: Vec<u64> = counts.into_values().collect();
    n.sort_unstable_by(|a, b| b.cmp(a));
    let all: u64 = n.iter().sum();
    [1, 10, 100, 1000].map(|k| n.iter().take(k).sum::<u64>() as f64 * 100.0 / all.max(1) as f64)
}

/// A piece of `n` letters (with their marks) from inside `text`, without punctuation, Latin
/// words or numbers (cut in two, those aren't found by either index).
pub fn piece(rng: &mut Rng, text: &str, n: usize) -> Option<String> {
    let mut at = rng.below(text.len());
    while !text.is_char_boundary(at) {
        at += 1;
    }
    let mut out = String::new();
    let mut have = 0;
    for c in text[at..].chars() {
        if is_combining_mark(c) {
            if have > 0 {
                out.push(c);
            }
        } else if have == n {
            return Some(out);
        } else if c.is_alphanumeric() && !c.is_ascii() {
            out.push(c);
            have += 1;
        } else {
            return None;
        }
    }
    None
}
