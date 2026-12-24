// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Simplified/traditional script detection for lyric matching
/// (1.1.7). Lyrics keep their original script — a simplified song
/// gets simplified lyrics, a traditional song keeps traditional —
/// so automatic selection scores candidates by script agreement
/// with the track instead of converting text for display.
enum ChineseScript {
    /// Characters whose simplified and traditional forms differ,
    /// common in song titles and lyrics. Detection only needs the
    /// distinctive subset, not a full conversion table.
    private static let traditionalOnly: Set<Character> = Set(
        "丟亂亞來倉個們倫偉偽傘傭傳債傷傾僅僑僥價儀億儉償優兌內兩冊凍凱別刪則剛創劇劉劍劑勁動務勞勢勳勵勸勻匯區協卻厭厲喪喬單嚴國壓夥寫岡幾廁廂廈廚廟廠廢廣廬廳張強彈彌彎彥徑從復徵徹愛態慘慣慮慶憂憐憑憫憲憶懇應懲懶懷懸戀戰戲戶拋挾捨掃掄掙掛採揀換揮損搖搗搶摟撈撐撥撲擁擄擊擋擔據擠擲擴擺擾攏攔攙攢攣攤攪攬敗敘敵數斂斃斬斷於時晉晝暈暉暢暫曉曖曠曬書會朧東條楊楓極構槍槓槳樁樂樑樓標樞樣樸樹樺橋機橫檔檢檸櫃櫚櫻欄權歎歐歡歲歷歸殺殼毀氣氫決況涼淚淨減湊滿漢為烏無煙熱燈燒營爭爾牆牽犧獲獸獻現環產畝畫異當疊盜監盤盧眾睜瞭碼磚礦祕禍禪禮種稱積穩窩窮窺競筆節範築簡簽籃粧糧糾紀約紅紋納紐純紗紙級紛絲義習聞聯聰聲職聽腦腳腸膚臉臟臨與興舉舊茲莊華萬葉蘭虧衝裡親豐買賣軍辦農這連進運過達遠適遲選還邊郵鄉鄭鄰醫釘針銀銅錢鏡鐘鐵鑰閃閉開關養餘馮體鬥鳳麗麼點黨"
    )
    private static let simplifiedOnly: Set<Character> = Set(
        "万与东丝丢两严丧个丰临为丽举么义乌乐乔习乡书买乱了争于亏亚产亩亲亿仅从仓仪们价众优伙会伞伟传伤伦伪体余佣侥侨俭债倾偿兑党兰关兴兹养兽内冈册写军农冯冲决况冻净凉减凑几凤凭凯击刘则刚创删别剂剑剧劝办务动励劲劳势勋匀区医华协单卖卢却厂厅历厉压厌厕厢厦厨叙叠叶叹听国墙声壳复妆宪尔岁广庄庆庐应庙废开异张弥弯弹强归当彦彻征径忆忧怀态怜恋恳悬悯惨惩惯懒戏战户扑扩扫扰抛抡抢担拢拣拥拦拨挂挛挟挡挣挤挥捞损换捣据掳掷揽搀搂搅摆摇摊撑攒敌敛数斗斩断无旧时旷昼晋晒晓晕晖暂暧朴机杀权杠条来杨极构枢枪枫柜柠标栏树样档桥桦桨桩梁检楼榈横樱欢欧毁毙气氢汇汉泪满灯点烟烧热爱牵牺献环现画畅监盗盘睁矿码砖礼祸禅种秘积称稳穷窝窥竞笔筑签简篮粮纠红约级纪纯纱纳纷纸纹纽职联聪肠肤胧脏脑脚脸舍节范获营虑败边达过运还这进远连迟适选邮邻郑采里针钉钟钥钱铁铜银镜闪闭闻"
    )

    /// >0 traditional-leaning, <0 simplified-leaning, 0 unknown.
    /// Ratio of distinctive characters, so a mostly-simplified
    /// text with one traditional character does not flip.
    static func leaning(of text: String) -> Double {
        var traditional = 0
        var simplified = 0
        for character in text {
            if traditionalOnly.contains(character) { traditional += 1 }
            else if simplifiedOnly.contains(character) { simplified += 1 }
        }
        let total = traditional + simplified
        guard total > 0 else { return 0 }
        return Double(traditional - simplified) / Double(total)
    }
}
