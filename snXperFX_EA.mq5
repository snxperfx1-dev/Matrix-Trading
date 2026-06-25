//+------------------------------------------------------------------+
//|                                                  snXperFX_EA.mq5  |
//|         snXper FX  -  MT5 Algorithm (Master Spec v1.0)            |
//|                                                                  |
//|  A multi-module, state-driven Expert Advisor implementing the    |
//|  snXper FX structural methodology:                               |
//|                                                                  |
//|    Structural Cascade (Monthly->M1, bias + BOS/CHoCH)            |
//|       -> Phase State Machine (5-phase structural cycle)          |
//|       -> Daily Cycle State Machine (session model)               |
//|       -> Liquidity Pool Tracker                                  |
//|       -> POI Validation Engine (4-criterion hard filter)        |
//|       -> Order Flow Shift Detector (3-shift model)              |
//|       -> Process Checklist (ALL hard gates must pass)           |
//|       -> Execution + Risk Management                            |
//|       -> Exit / Position Management                             |
//|       -> Audit Logger (CSV)                                     |
//|                                                                  |
//|  No indicator crossovers. Every decision cascades from top-down  |
//|  structural analysis and is gated by a deterministic checklist.  |
//|  Execution plumbing (CTrade, lot sizing, margin/trade guards)    |
//|  follows the proven patterns of the Letra37 port.                |
//+------------------------------------------------------------------+
#property copyright "snXper FX"
#property version   "1.00"
#property strict
#property description "snXper FX - structural / liquidity / order-flow EA built to the Master Spec v1.0."

#include <Trade/Trade.mqh>
#include <Trade/PositionInfo.mqh>
#include <Trade/SymbolInfo.mqh>
#include <Trade/AccountInfo.mqh>

//==================================================================
// SECTION 2 - ENUMERATIONS & CONSTANTS
//==================================================================

//--- Structural bias ---
enum ENUM_BIAS
  {
   BIAS_BULLISH  = 1,
   BIAS_BEARISH  = -1,
   BIAS_NEUTRAL  = 0
  };

//--- 5-phase structural cycle ---
enum ENUM_STRUCTURAL_PHASE
  {
   PHASE_1       = 1,   // Corrective pullback to external POI
   PRE_PHASE_2A  = 2,   // Arriving at POI; internal liquidity building
   PHASE_2       = 3,   // Institutional interaction; FU candle
   PHASE_3       = 4,   // 3-shift OFB complete; entry zone
   PHASE_4       = 5,   // Expansion impulse underway
   PHASE_5       = 6    // New external structural landmark created
  };

//--- Trade lifecycle states ---
enum ENUM_TRADE_STATE
  {
   TS_IDLE             = 0,
   TS_POI_WATCH        = 1,
   TS_PRE_PHASE_2A     = 2,
   TS_PHASE_2          = 3,
   TS_ORDER_FLOW_SHIFT = 4,
   TS_ENTRY_PENDING    = 5,
   TS_OPEN_INITIAL     = 6,
   TS_OPEN_RUNNER      = 7,
   TS_BREAK_EVEN       = 8,
   TS_SCALING          = 9,
   TS_CLOSED_WIN       = 10,
   TS_CLOSED_LOSS      = 11,
   TS_CLOSED_BREAKEVEN = 12,
   TS_INVALIDATED      = 13
  };

//--- Daily cycle states ---
enum ENUM_DAILY_CYCLE_STATE
  {
   DC_SYDNEY_RANGE_BUILDING = 0,
   DC_ALGORITHM_RAID        = 1,
   DC_ASIA_RANGE_FORMING    = 2,
   DC_ASIA_EXPANSION        = 3,
   DC_FRANKFURT_RAID        = 4,
   DC_LONDON_OPEN           = 5,
   DC_NY_CROSS_RAID         = 6,
   DC_EXPANSION             = 7,
   DC_LATE_SESSION          = 8,
   DC_DAILY_CLOSE           = 9
  };

//--- Daily cycle type ---
enum ENUM_DAILY_CYCLE_TYPE
  {
   DCT_BULLISH      = 1,
   DCT_BEARISH      = -1,
   DCT_UNDETERMINED = 0
  };

//--- Session model ---
enum ENUM_SESSION_MODEL
  {
   SM_TWO_SIDED = 0,   // Both Asia H and L raided in same day
   SM_ONE_SIDED = 1    // Only one side raided; rare variant
  };

//--- POI type ---
enum ENUM_POI_TYPE
  {
   POI_NONE   = 0,
   POI_DEMAND = 1,
   POI_SUPPLY = -1
  };

//--- Entry type ---
enum ENUM_ENTRY_TYPE
  {
   ENTRY_REFINED    = 0,   // M5/M2/M1 precision - preferred
   ENTRY_AGGRESSIVE = 1    // HTF zone only; wider stop; smaller size
  };

//--- Liquidity pool type ---
enum ENUM_LIQUIDITY_TYPE
  {
   LIQ_EQUAL_HIGHS    = 0,
   LIQ_EQUAL_LOWS     = 1,
   LIQ_TRENDLINE_HIGH = 2,
   LIQ_TRENDLINE_LOW  = 3,
   LIQ_ASIA_HIGH      = 4,
   LIQ_ASIA_LOW       = 5,
   LIQ_SYDNEY_HIGH    = 6,
   LIQ_SYDNEY_LOW     = 7,
   LIQ_LONDON_HIGH    = 8,
   LIQ_LONDON_LOW     = 9,
   LIQ_PREV_DAY_HIGH  = 10,
   LIQ_PREV_DAY_LOW   = 11,
   LIQ_WEEK_HIGH      = 12,
   LIQ_WEEK_LOW       = 13,
   LIQ_ROUND_NUMBER   = 14
  };

//--- Order flow break type ---
enum ENUM_OFB_TYPE
  {
   OFB_NONE     = 0,
   OFB_EXTERNAL = 1,   // First shift
   OFB_INTERNAL = 2,   // Second shift
   OFB_FINAL    = 3    // Third shift - entry permitted
  };

//--- BOS strength ---
enum ENUM_BOS_STRENGTH
  {
   BOS_IMPULSIVE = 0,  // Clean body through level
   BOS_WICK_ONLY = 1   // Wick poke; not confirmed continuation
  };

//--- Timeframe stack indexing (spec section 20) ---
#define TF_COUNT       11
#define TF_IDX_MN1     0   // Monthly
#define TF_IDX_W1      1   // Weekly
#define TF_IDX_D1      2   // Daily
#define TF_IDX_H8      3   // H8/H12
#define TF_IDX_H4      4   // H4  <- primary entry TF
#define TF_IDX_H1      5   // H1  <- confirmation TF
#define TF_IDX_M30     6   // M30 <- POI zone identification
#define TF_IDX_M15     7   // M15 <- POI refinement level 1
#define TF_IDX_M5      8   // M5  <- POI refinement level 2
#define TF_IDX_M2      9   // M2  <- POI refinement level 3 (ideal)
#define TF_IDX_M1      10  // M1  <- precision entry candle

//--- Constants ---
#define GOLD_SESSION_OPEN_GMT    23
#define GOLD_CLOSE_WARN_GMT      21
#define GOLD_SPREAD_BUFFER_PIPS   4
#define FX_SESSION_OPEN_GMT      22

#define ALG_SYDNEY_RAID_HOUR     0
#define ALG_ASIA_T_HIGH_HOUR     3
#define ALG_ASIA_LOW_HOUR        5
#define ALG_FRANKFURT_HOUR       7
#define ALG_NY_CROSS_HOUR        12
#define ALG_LATE_SESSION_HOUR    16
#define ALG_DAILY_CLOSE_HOUR     21

#define DEFAULT_MAX_RISK_PCT      1.5
#define DEFAULT_MAX_TOTAL_RISK    3.0
#define DEFAULT_COUNTER_RISK_PCT  0.5
#define DEFAULT_MAX_POSITIONS     3
#define DEFAULT_MIN_RR            10.0
#define DEFAULT_HARD_TP_PIPS      40
#define DEFAULT_GOLD_STOP_MAX      6
#define DAILY_LOSS_LIMIT_PCT       3.0
#define WEEKLY_LOSS_LIMIT_PCT      5.0

#define NA  (-DBL_MAX)


//==================================================================
// SECTION 3 - DATA STRUCTURES
//==================================================================

//--- TFState - per-timeframe structural state ---
struct TFState
  {
   ENUM_BIAS             bias;
   double                externalHigh;
   double                externalLow;
   double                lastBOSPrice;
   datetime              lastBOSTime;
   ENUM_BOS_STRENGTH     bosStrength;
   bool                  chochDetected;
   double                chochPrice;
   datetime              chochTime;
   ENUM_STRUCTURAL_PHASE currentPhase;
   string                timeframeLabel;
   ENUM_TIMEFRAMES       mtPeriod;
   // internal-trend bookkeeping (corrective leg structure)
   double                lastSwingHigh;
   double                lastSwingLow;
   double                prevSwingHigh;
   double                prevSwingLow;
  };

//--- LiquidityPool ---
struct LiquidityPool
  {
   double               price;
   ENUM_LIQUIDITY_TYPE  type;
   datetime             createdTime;
   double               pipDisplacement;
   double               estimatedLots;
   bool                 isGrabbed;
   datetime             raidTime;
   string               label;
  };

//--- POI - Point of Interest ---
struct POI
  {
   double          priceHigh;
   double          priceLow;
   double          precisionLevel;       // "last liquidity left of POI"
   ENUM_TIMEFRAMES originTimeframe;
   ENUM_TIMEFRAMES refinedTimeframe;
   ENUM_POI_TYPE   type;
   // 4 criteria - ALL must be true for isValid = true
   bool            c1_lastSellBuyZone;
   bool            c2_freeLiquidityIncoming;
   bool            c3_belowFlipZone;
   bool            c4_precisionLeft;
   bool            isValid;
   double          flipZonePrice;
   datetime        identifiedTime;
   bool            isActive;
  };

//--- ProcessChecklist - must be TRUE before order placement ---
struct ProcessChecklist
  {
   bool step1_structureCascade;
   bool step1_timeframeLabelsSet;
   bool step2_phaseIdentified;
   bool step2_correctPhase;
   bool step3_poiIdentified;
   bool step3_allCriteriaPass;
   bool step4_liquidityMapped;
   bool step4_liquidityIncoming;
   bool step5_ofb1_external;
   bool step5_ofb2_internal;
   bool step5_ofb3_final;
   bool step6_entryRefined;
   bool step6_fuCandle;
   bool step7_timeOK;
   bool step7_hardTPSet;
   bool step8_correlationOK;
   bool step8_noImmediateNews;

   //--- Hard gates only - soft rules are advisory ---
   bool allPass()
     {
      return step1_structureCascade && step2_correctPhase &&
             step3_allCriteriaPass && step5_ofb3_final &&
             step6_fuCandle && step7_timeOK && step8_correlationOK &&
             step8_noImmediateNews;
     }
   void reset()
     {
      step1_structureCascade=false; step1_timeframeLabelsSet=false;
      step2_phaseIdentified=false;  step2_correctPhase=false;
      step3_poiIdentified=false;    step3_allCriteriaPass=false;
      step4_liquidityMapped=false;  step4_liquidityIncoming=false;
      step5_ofb1_external=false;    step5_ofb2_internal=false; step5_ofb3_final=false;
      step6_entryRefined=false;     step6_fuCandle=false;
      step7_timeOK=false;           step7_hardTPSet=false;
      step8_correlationOK=false;    step8_noImmediateNews=false;
     }
  };

//--- TradeRecord - one trade, including full audit trail ---
struct TradeRecord
  {
   ulong            ticketId;
   string           symbol;
   int              direction;          // 1 = LONG, -1 = SHORT
   double           entryPrice;
   double           stopLoss;
   double           stopLossPips;
   double           tp1;
   double           tp2;
   double           hardTP;
   double           lots;
   double           riskPct;
   double           riskUSD;
   double           rRatio;
   ENUM_ENTRY_TYPE  entryType;
   ENUM_TRADE_STATE state;
   datetime         openTime;
   datetime         closeTime;
   double           exitPrice;
   double           pnlPips;
   double           pnlUSD;
   bool             stepsFollowed;
   bool             structureCorrect;
   bool             poiValid;
   bool             threeShiftComplete;
   string           notes;
   string           failureStep;
  };

//--- RiskParams ---
struct RiskParams
  {
   double accountBalance;
   double riskPct;
  };

//--- MarketState - top-level container ---
struct MarketState
  {
   string                 symbol;
   ENUM_STRUCTURAL_PHASE  phase;          // primary entry-TF phase
   ENUM_DAILY_CYCLE_TYPE  dailyCycleType;
   ENUM_SESSION_MODEL     sessionModel;
   ENUM_DAILY_CYCLE_STATE dailyCycleState;
   POI                    activePOI;
   bool                   hasPOI;
   ENUM_BIAS              dxyBias;
   ENUM_BIAS              eurusdBias;
   ENUM_BIAS              yenBasketBias;
   ENUM_BIAS              us30Bias;
   double                 dailyOpenPrice;
   double                 sydneyHigh;
   double                 sydneyLow;
   double                 asiaHigh;
   double                 asiaLow;
   double                 londonHigh;
   double                 londonLow;
   double                 tHigh;
   double                 tLow;
   double                 trueHighOfDay;
   double                 trueLowOfDay;
   bool                   tldPrinted;
   bool                   thdPrinted;
   ENUM_TRADE_STATE       tradeState;
  };


//==================================================================
// SECTION 17 - INPUT PARAMETERS
//==================================================================
input group "=== Risk Management ==="
input double InpRiskPct           = 1.5;    // Max risk % per trade
input double InpMaxTotalRisk      = 3.0;    // Max total open risk %
input double InpCounterRiskPct    = 0.5;    // Counter-trend max risk %
input int    InpMaxPositions      = 3;      // Max simultaneous trades
input double InpHardTPPips        = 40;     // Hard TP pips (fatigue/sleep/close)
input double InpGoldStopMax       = 6;      // Max stop pips (Gold refined)
input double InpMaxLot            = 50.0;   // Absolute lot cap
input double InpDailyLossPct      = 3.0;    // Daily loss halt %
input double InpWeeklyLossPct     = 5.0;    // Weekly loss reduce-sizing %

input group "=== Structural Analysis ==="
input bool   InpUseMonthly        = true;   // Include monthly in cascade
input bool   InpUseWeekly         = true;   // Include weekly in cascade
input int    InpEntryTF           = 240;    // Entry timeframe (minutes; 240=H4)
input int    InpRefinementTF      = 2;      // Refinement TF (minutes; 2=M2)
input int    InpPivotLen          = 3;      // Swing pivot strength (bars each side)
input int    InpStructBars        = 300;    // Bars analysed per timeframe
input double InpImpulseAtrMult    = 1.2;    // Min body/ATR for impulsive BOS

input group "=== Session & Timing ==="
input bool   InpIsGold            = true;   // Gold (true) or FX (false)
input bool   InpEnforceDeadZone   = true;   // Block entries in Sydney building/raid
input bool   InpRequireNYCross    = false;  // Only enter NY Cross window
input bool   InpAutoHardTP        = true;   // Auto hard TP near close
input int    InpGMTOffsetHours    = 0;      // Manual server->GMT offset (0=auto)

input group "=== POI Engine ==="
input double InpFlipZoneTolerance = 2.0;    // Pips tolerance for flip zone
input double InpFib618            = 0.618;  // Inducement zone start (Fib)
input double InpFib705            = 0.705;  // Inducement zone end   (Fib)
input bool   InpRequireAllCriteria= true;   // Enforce all 4 POI criteria (HARD)
input double InpEqualTolPips      = 2.0;    // Equal high/low tolerance (pips)

input group "=== Order Flow ==="
input bool   InpRequire3Shifts    = true;   // Require 3 OFB shifts (else aggressive)
input double InpAggressiveSizeMult= 0.5;    // Size multiplier for aggressive entries

input group "=== Correlation ==="
input string InpDXYSymbol         = "DXY";       // DXY instrument name
input string InpEURUSDSymbol      = "EURUSD";    // EURUSD symbol
input string InpUS30Symbol        = "US30";      // US30/DJIA symbol
input string InpYenBasketSymbol   = "JPYBASKET"; // Yen basket symbol
input bool   InpEnableCorrelation = true;        // Require correlation check

input group "=== Audit ==="
input string InpLogFile           = "snxper_audit.csv"; // Log file path
input bool   InpLogAllTrades      = true;   // Log every trade (required)
input int    InpReviewInterval    = 100;    // Periodic review interval (trades)

input group "=== Execution ==="
input ulong  InpMagic             = 370001; // Magic number
input int    InpDeviation         = 30;     // Max slippage (points)
input int    InpMaxSpreadPoints   = 0;      // Reject spread above (points); 0=off
input double InpMarginBufferPct   = 5.0;    // Free-margin buffer %
input bool   InpHaltOnLowMargin   = true;   // Halt new entries if margin < 200%

//==================================================================
// GLOBALS
//==================================================================
CTrade        trade;
CPositionInfo posinfo;
CSymbolInfo   sym;
CAccountInfo  gAccount;

MarketState      g_ms;
TFState          g_tf[TF_COUNT];
ProcessChecklist g_chk;
RiskParams       g_rp;
TradeRecord      g_active;

LiquidityPool    g_liquidity[];   // liquidity map (global collection)

datetime g_lastBarTime  = 0;
datetime g_lastEntryBar = 0;
datetime g_dayStamp     = 0;
datetime g_weekStamp    = 0;
double   g_dailyPnL     = 0.0;
double   g_weeklyPnL    = 0.0;
int      g_consecLosses = 0;
datetime g_lastStopTime = 0;
int      g_tradesLogged = 0;
bool     g_haltTrading  = false;
bool     g_reduceSizing = false;
string   g_entryBlock   = "-";

ENUM_TIMEFRAMES g_entryPeriod = PERIOD_H4;
ENUM_TIMEFRAMES g_refinePeriod= PERIOD_M2;
int             g_entryTFIdx  = TF_IDX_H4;


//==================================================================
// SECTION U - UTILITY HELPERS
//==================================================================

//--- numeric helpers ---
bool   naf(const double v)            { return(v==NA || v==EMPTY_VALUE); }
double clampd(double v,double lo,double hi){ return(v<lo?lo:(v>hi?hi:v)); }
double NormPrice(const double p)      { return(NormalizeDouble(p,_Digits)); }

//--- pip size: 1 pip = 10 points on 5/3-digit symbols, else 1 point ---
double PipSize(const string symbol)
  {
   int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   if(point<=0.0) point=_Point;
   if(digits==3 || digits==5) return(point*10.0);
   return(point);
  }
double PipSizeC(){ return(PipSize(_Symbol)); }

//--- symbol normalisation: detect gold regardless of broker suffix ---
bool IsGoldSymbol(const string symbol)
  {
   string s=symbol;
   StringToUpper(s);
   return(StringFind(s,"XAU")>=0 || StringFind(s,"GOLD")>=0);
  }

//--- GMT hour with manual / auto offset ---
int GetGMTHour(datetime t)
  {
   datetime g;
   if(InpGMTOffsetHours!=0)
      g=t-(datetime)(InpGMTOffsetHours*3600);
   else
      g=TimeGMT() + (t-TimeCurrent());   // approximate: server->GMT shift
   MqlDateTime dt; TimeToStruct(g,dt);
   return(dt.hour);
  }

//--- ENUM_TIMEFRAMES from minutes input ---
ENUM_TIMEFRAMES PeriodFromMinutes(int m)
  {
   switch(m)
     {
      case 1:     return(PERIOD_M1);
      case 2:     return(PERIOD_M2);
      case 3:     return(PERIOD_M3);
      case 5:     return(PERIOD_M5);
      case 15:    return(PERIOD_M15);
      case 30:    return(PERIOD_M30);
      case 60:    return(PERIOD_H1);
      case 240:   return(PERIOD_H4);
      case 480:   return(PERIOD_H8);
      case 1440:  return(PERIOD_D1);
      case 10080: return(PERIOD_W1);
      case 43200: return(PERIOD_MN1);
     }
   return(PERIOD_H4);
  }

//--- map a TF stack index to its MT5 period ---
ENUM_TIMEFRAMES PeriodForIdx(int idx)
  {
   switch(idx)
     {
      case TF_IDX_MN1: return(PERIOD_MN1);
      case TF_IDX_W1:  return(PERIOD_W1);
      case TF_IDX_D1:  return(PERIOD_D1);
      case TF_IDX_H8:  return(PERIOD_H8);
      case TF_IDX_H4:  return(PERIOD_H4);
      case TF_IDX_H1:  return(PERIOD_H1);
      case TF_IDX_M30: return(PERIOD_M30);
      case TF_IDX_M15: return(PERIOD_M15);
      case TF_IDX_M5:  return(PERIOD_M5);
      case TF_IDX_M2:  return(PERIOD_M2);
      case TF_IDX_M1:  return(PERIOD_M1);
     }
   return(PERIOD_CURRENT);
  }
string LabelForIdx(int idx)
  {
   string a[TF_COUNT]={"MN1","W1","D1","H8","H4","H1","M30","M15","M5","M2","M1"};
   if(idx>=0 && idx<TF_COUNT) return(a[idx]);
   return("?");
  }

//--- ATR on a timeframe (simple average true range over n bars, shifted) ---
double ATRtf(const string symbol,ENUM_TIMEFRAMES tf,int period,int shift=1)
  {
   int need=period+shift+1;
   double h[],l[],c[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true); ArraySetAsSeries(c,true);
   if(CopyHigh(symbol,tf,0,need+1,h)<need || CopyLow(symbol,tf,0,need+1,l)<need ||
      CopyClose(symbol,tf,0,need+1,c)<need)
      return(0.0);
   double sum=0.0;
   for(int i=shift;i<shift+period;i++)
     {
      double tr=MathMax(h[i]-l[i],MathMax(MathAbs(h[i]-c[i+1]),MathAbs(l[i]-c[i+1])));
      sum+=tr;
     }
   return(sum/period);
  }

//------------------------------------------------------------------
// SWING / PIVOT DETECTION
// Series-indexed arrays (index 0 = most recent). A swing high at index i
// requires high[i] strictly >= the `len` highs on each side. Returns the
// bar index (in the series array) of the most recent confirmed swing.
//------------------------------------------------------------------
bool IsSwingHigh(const double &h[],int i,int len,int total)
  {
   if(i-len<0 || i+len>=total) return(false);
   double v=h[i];
   for(int k=1;k<=len;k++)
      if(h[i-k]>v || h[i+k]>v) return(false);
   return(true);
  }
bool IsSwingLow(const double &l[],int i,int len,int total)
  {
   if(i-len<0 || i+len>=total) return(false);
   double v=l[i];
   for(int k=1;k<=len;k++)
      if(l[i-k]<v || l[i+k]<v) return(false);
   return(true);
  }

//--- find the N most recent swing highs/lows; fills price+index arrays (newest first) ---
int CollectSwingHighs(const double &h[],int total,int len,int maxN,double &prices[],int &idxs[])
  {
   ArrayResize(prices,maxN); ArrayResize(idxs,maxN);
   int found=0;
   for(int i=len; i<total-len && found<maxN; i++)
      if(IsSwingHigh(h,i,len,total))
        { prices[found]=h[i]; idxs[found]=i; found++; }
   ArrayResize(prices,found); ArrayResize(idxs,found);
   return(found);
  }
int CollectSwingLows(const double &l[],int total,int len,int maxN,double &prices[],int &idxs[])
  {
   ArrayResize(prices,maxN); ArrayResize(idxs,maxN);
   int found=0;
   for(int i=len; i<total-len && found<maxN; i++)
      if(IsSwingLow(l,i,len,total))
        { prices[found]=l[i]; idxs[found]=i; found++; }
   ArrayResize(prices,found); ArrayResize(idxs,found);
   return(found);
  }

//==================================================================
// EXECUTION PLUMBING (lot sizing, position helpers - Letra patterns)
//==================================================================
double MoneyPerPipPerLot(const string symbol)
  {
   double tickVal =SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_VALUE);
   double tickSize=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   if(tickSize<=0.0) tickSize=SymbolInfoDouble(symbol,SYMBOL_POINT);
   if(tickSize<=0.0) return(0.0);
   return(tickVal*(PipSize(symbol)/tickSize));
  }

double NormalizeLot(const string symbol,double lot)
  {
   double minlot=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MIN);
   double maxlot=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MAX);
   double step  =SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP);
   if(step<=0.0) step=0.01;
   lot=MathFloor(lot/step)*step;
   if(lot<minlot) lot=minlot;
   if(lot>maxlot) lot=maxlot;
   if(lot>InpMaxLot) lot=InpMaxLot;
   return(lot);
  }

double MinStopDist(const string symbol)
  {
   double point=SymbolInfoDouble(symbol,SYMBOL_POINT);
   double sl=(double)SymbolInfoInteger(symbol,SYMBOL_TRADE_STOPS_LEVEL)*point;
   double fr=(double)SymbolInfoInteger(symbol,SYMBOL_TRADE_FREEZE_LEVEL)*point;
   return(MathMax(sl,fr));
  }

int CountOwnPositions()
  {
   int n=0;
   for(int q=PositionsTotal()-1;q>=0;q--)
     {
      ulong tk=PositionGetTicket(q);
      if(tk==0) continue;
      if(PositionGetInteger(POSITION_MAGIC)==(long)InpMagic &&
         PositionGetString(POSITION_SYMBOL)==_Symbol) n++;
     }
   return(n);
  }
int OwnPositionDir()
  {
   for(int q=PositionsTotal()-1;q>=0;q--)
     {
      ulong tk=PositionGetTicket(q);
      if(tk==0) continue;
      if(PositionGetInteger(POSITION_MAGIC)==(long)InpMagic &&
         PositionGetString(POSITION_SYMBOL)==_Symbol)
         return(PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY?1:-1);
     }
   return(0);
  }

bool TradingEnabled()
  {
   if(MQLInfoInteger(MQL_TESTER)) return(true);
   if(!TerminalInfoInteger(TERMINAL_CONNECTED))     return(false);
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED)) return(false);
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED))           return(false);
   if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))   return(false);
   if(!AccountInfoInteger(ACCOUNT_TRADE_EXPERT))    return(false);
   return(true);
  }
bool MarginOK(const int dir,const double lot,const double price)
  {
   if(InpHaltOnLowMargin)
     {
      double mlvl=AccountInfoDouble(ACCOUNT_MARGIN_LEVEL);
      if(mlvl>0.0 && mlvl<200.0) return(false);
     }
   double need=0.0;
   ENUM_ORDER_TYPE ot=(dir==1?ORDER_TYPE_BUY:ORDER_TYPE_SELL);
   if(!OrderCalcMargin(ot,_Symbol,lot,price,need)) return(true);
   double freeM=AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   double buffer=1.0-clampd(InpMarginBufferPct,0.0,90.0)/100.0;
   return(need<=freeM*buffer);
  }
bool SpreadOK()
  {
   if(InpMaxSpreadPoints<=0) return(true);
   long sp=SymbolInfoInteger(_Symbol,SYMBOL_SPREAD);
   return(sp<=InpMaxSpreadPoints);
  }


//==================================================================
// MODULE 1 - STRUCTURAL CASCADE  (spec section 4 / 5)
// Builds the top-down TF stack: bias, external highs/lows, BOS events,
// CHoCH detection. Bias derived from the sequence of confirmed swings:
//   higher highs + higher lows  -> bullish
//   lower lows  + lower highs    -> bearish
//==================================================================
void Structural_BuildTF(const string symbol,int idx)
  {
   TFState st;       // local working copy
   st.mtPeriod       = PeriodForIdx(idx);
   st.timeframeLabel = LabelForIdx(idx);
   st.bias           = BIAS_NEUTRAL;
   st.bosStrength    = BOS_WICK_ONLY;
   st.chochDetected  = false;
   st.currentPhase   = g_tf[idx].currentPhase; // preserve phase across rebuilds

   int total=InpStructBars;
   double h[],l[],c[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true); ArraySetAsSeries(c,true);
   int gh=CopyHigh(symbol,st.mtPeriod,0,total,h);
   int gl=CopyLow (symbol,st.mtPeriod,0,total,l);
   int gc=CopyClose(symbol,st.mtPeriod,0,total,c);
   if(gh<50 || gl<50 || gc<50){ g_tf[idx]=st; return; }
   total=MathMin(gh,MathMin(gl,gc));

   double shP[],slP[]; int shI[],slI[];
   int nH=CollectSwingHighs(h,total,InpPivotLen,6,shP,shI);
   int nL=CollectSwingLows (l,total,InpPivotLen,6,slP,slI);

   st.externalHigh = (nH>0? shP[0] : h[ArrayMaximum(h,0,MathMin(total,50))]);
   st.externalLow  = (nL>0? slP[0] : l[ArrayMinimum(l,0,MathMin(total,50))]);
   st.lastSwingHigh= (nH>0? shP[0] : st.externalHigh);
   st.lastSwingLow = (nL>0? slP[0] : st.externalLow);
   st.prevSwingHigh= (nH>1? shP[1] : st.lastSwingHigh);
   st.prevSwingLow = (nL>1? slP[1] : st.lastSwingLow);

   //--- bias from swing sequence ---
   bool hh=(nH>1 && shP[0]>shP[1]);
   bool hl=(nL>1 && slP[0]>slP[1]);
   bool lh=(nH>1 && shP[0]<shP[1]);
   bool ll=(nL>1 && slP[0]<slP[1]);
   if(hh && hl)      st.bias=BIAS_BULLISH;
   else if(lh && ll) st.bias=BIAS_BEARISH;
   else              st.bias=BIAS_NEUTRAL;

   //--- BOS detection: latest CLOSED bar beyond the most recent external swing ---
   double atr=ATRtf(symbol,st.mtPeriod,14,1);
   double body=MathAbs(c[1]-c[2]);
   bool impulsive=(atr>0.0 && body>=atr*InpImpulseAtrMult);
   st.lastBOSPrice=0.0; st.lastBOSTime=0;
   if(nH>0 && c[1]>shP[0])
     {
      st.lastBOSPrice=shP[0];
      st.lastBOSTime =TimeCurrent();
      st.bosStrength =(impulsive && (h[1]>shP[0] && c[1]>shP[0]))?BOS_IMPULSIVE:BOS_WICK_ONLY;
     }
   else if(nL>0 && c[1]<slP[0])
     {
      st.lastBOSPrice=slP[0];
      st.lastBOSTime =TimeCurrent();
      st.bosStrength =(impulsive && (l[1]<slP[0] && c[1]<slP[0]))?BOS_IMPULSIVE:BOS_WICK_ONLY;
     }

   //--- CHoCH: break against the prevailing swing trend (closed bar) ---
   if(st.bias==BIAS_BEARISH && nH>0 && c[1]>st.prevSwingHigh)
     { st.chochDetected=true; st.chochPrice=st.prevSwingHigh; st.chochTime=TimeCurrent(); }
   else if(st.bias==BIAS_BULLISH && nL>0 && c[1]<st.prevSwingLow)
     { st.chochDetected=true; st.chochPrice=st.prevSwingLow; st.chochTime=TimeCurrent(); }

   g_tf[idx]=st;
  }

void StructuralCascade_Build(const string symbol)
  {
   for(int idx=0;idx<TF_COUNT;idx++)
     {
      if(idx==TF_IDX_MN1 && !InpUseMonthly){ g_tf[idx].bias=BIAS_NEUTRAL; g_tf[idx].timeframeLabel=LabelForIdx(idx); continue; }
      if(idx==TF_IDX_W1  && !InpUseWeekly ){ g_tf[idx].bias=BIAS_NEUTRAL; g_tf[idx].timeframeLabel=LabelForIdx(idx); continue; }
      Structural_BuildTF(symbol,idx);
     }
  }

//--- aggregate HTF bias (Monthly..H1) into a single directional read ---
ENUM_BIAS HTF_Bias()
  {
   int score=0;
   int idxs[5]={TF_IDX_W1,TF_IDX_D1,TF_IDX_H8,TF_IDX_H4,TF_IDX_H1};
   for(int k=0;k<5;k++) score+=(int)g_tf[idxs[k]].bias;
   if(score>0)  return(BIAS_BULLISH);
   if(score<0)  return(BIAS_BEARISH);
   return(BIAS_NEUTRAL);
  }

//--- HTF external landmark broken against bias? (invalidation trigger) ---
bool HTFLandmarkBrokenAgainst(int dir)
  {
   // dir = trade direction (1 long / -1 short). For a long, a close below
   // the H4 external low breaks structure against us.
   double c=iClose(_Symbol,g_entryPeriod,0);
   if(c<=0) return(false);
   if(dir==1)  return(c < g_tf[TF_IDX_H4].externalLow  && g_tf[TF_IDX_H4].externalLow>0);
   if(dir==-1) return(c > g_tf[TF_IDX_H4].externalHigh && g_tf[TF_IDX_H4].externalHigh>0);
   return(false);
  }

//==================================================================
// MODULE 2 - PHASE ENGINE  (spec section 5)
// Drives the 5-phase structural cycle on the entry TF. Phase is an
// OUTPUT of structure + POI interaction, never an arbitrary toggle.
//==================================================================
bool NewExternalLandmarkPrinted(int idx)
  {
   // A fresh external swing high (bull) or low (bear) just confirmed.
   return(g_tf[idx].lastBOSPrice>0.0 && g_tf[idx].bosStrength==BOS_IMPULSIVE);
  }
bool PriceInsidePOIZone(const POI &poi)
  {
   if(!poi.isActive) return(false);
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   return(bid<=poi.priceHigh && bid>=poi.priceLow);
  }
bool PriceBlowsThroughPOI(const POI &poi)
  {
   if(!poi.isActive) return(false);
   double c=iClose(_Symbol,g_entryPeriod,1);   // last closed bar
   double pip=PipSizeC();
   if(poi.type==POI_DEMAND) return(c < poi.priceLow  - pip*2);
   if(poi.type==POI_SUPPLY) return(c > poi.priceHigh + pip*2);
   return(false);
  }

void PhaseEngine_Update(int idx,ENUM_OFB_TYPE ofb,bool fuCandle)
  {
   ENUM_STRUCTURAL_PHASE p=g_tf[idx].currentPhase;
   POI poi=g_ms.activePOI;

   switch(p)
     {
      case PHASE_5:
         if(NewExternalLandmarkPrinted(idx)) p=PHASE_1;
         break;

      case PHASE_1:
         if(g_ms.hasPOI && PriceInsidePOIZone(poi)) p=PRE_PHASE_2A;
         break;

      case PRE_PHASE_2A:
         if(fuCandle && ofb>=OFB_EXTERNAL) p=PHASE_2;
         else if(g_ms.hasPOI && PriceBlowsThroughPOI(poi)) p=PHASE_1; // go deeper
         break;

      case PHASE_2:
         if(ofb==OFB_FINAL) p=PHASE_3;
         else if(g_ms.hasPOI && PriceBlowsThroughPOI(poi)) p=PHASE_1;
         break;

      case PHASE_3:
         if(CountOwnPositions()>0) p=PHASE_4; // entry executed; expansion begins
         break;

      case PHASE_4:
         if(NewExternalLandmarkPrinted(idx)) p=PHASE_5;
         break;
     }

   //--- bootstrap: if uninitialised, seed from current structure ---
   if(p==0)
     {
      if(g_ms.hasPOI && PriceInsidePOIZone(poi)) p=PRE_PHASE_2A;
      else                                       p=PHASE_1;
     }

   g_tf[idx].currentPhase=p;
   g_ms.phase=p;
  }


//==================================================================
// MODULE 3 - SESSION & TIMING  (spec sections 7 / 14)
//==================================================================
ENUM_DAILY_CYCLE_STATE Session_GetCurrentState(const string symbol)
  {
   int gmtHour=GetGMTHour(TimeCurrent());
   bool isGold=IsGoldSymbol(symbol);
   if(gmtHour==23 && isGold)          return(DC_SYDNEY_RANGE_BUILDING);
   if(gmtHour==0)                     return(DC_ALGORITHM_RAID);
   if(gmtHour>=1 && gmtHour<3)        return(DC_ASIA_RANGE_FORMING);
   if(gmtHour>=3 && gmtHour<5)        return(DC_ASIA_EXPANSION);
   if(gmtHour>=5 && gmtHour<7)        return(DC_FRANKFURT_RAID);
   if(gmtHour>=7 && gmtHour<12)       return(DC_LONDON_OPEN);
   if(gmtHour>=12 && gmtHour<13)      return(DC_NY_CROSS_RAID);
   if(gmtHour>=13 && gmtHour<17)      return(DC_EXPANSION);
   if(gmtHour>=17 && gmtHour<21)      return(DC_LATE_SESSION);
   if(gmtHour>=21)                    return(DC_DAILY_CLOSE);
   return(DC_SYDNEY_RANGE_BUILDING);
  }

bool Session_IsDeadZone(const string symbol)
  {
   bool isGold=IsGoldSymbol(symbol);
   int gmtHour=GetGMTHour(TimeCurrent());
   return((isGold && gmtHour==23) || gmtHour==0);
  }
bool Session_IsNearClose(const string symbol)
  {
   int gmtHour=GetGMTHour(TimeCurrent());
   return(gmtHour>=ALG_DAILY_CLOSE_HOUR);
  }

//--- real-time session H/L stamping (called from OnTick) ---
void Session_OnTick(const string symbol)
  {
   double bid=SymbolInfoDouble(symbol,SYMBOL_BID);
   if(bid<=0.0) return;
   ENUM_DAILY_CYCLE_STATE s=Session_GetCurrentState(symbol);
   g_ms.dailyCycleState=s;
   int gmtHour=GetGMTHour(TimeCurrent());

   if(s==DC_SYDNEY_RANGE_BUILDING)
     {
      if(bid>g_ms.sydneyHigh || g_ms.sydneyHigh==0.0) g_ms.sydneyHigh=bid;
      if(bid<g_ms.sydneyLow  || g_ms.sydneyLow ==0.0) g_ms.sydneyLow =bid;
     }
   if(s==DC_ASIA_RANGE_FORMING || s==DC_ASIA_EXPANSION)
     {
      if(bid>g_ms.asiaHigh || g_ms.asiaHigh==0.0) g_ms.asiaHigh=bid;
      if(bid<g_ms.asiaLow  || g_ms.asiaLow ==0.0) g_ms.asiaLow =bid;
      if(gmtHour==ALG_ASIA_T_HIGH_HOUR) g_ms.tHigh=MathMax(g_ms.tHigh,bid);
     }
   if(s==DC_LONDON_OPEN)
     {
      if(bid>g_ms.londonHigh || g_ms.londonHigh==0.0) g_ms.londonHigh=bid;
      if(bid<g_ms.londonLow  || g_ms.londonLow ==0.0) g_ms.londonLow =bid;
     }
   if(s==DC_NY_CROSS_RAID)
     {
      if(g_ms.dailyCycleType==DCT_BULLISH && (g_ms.trueLowOfDay==0.0 || bid<g_ms.trueLowOfDay))
        { g_ms.trueLowOfDay=bid; g_ms.tldPrinted=true; }
      if(g_ms.dailyCycleType==DCT_BEARISH && bid>g_ms.trueHighOfDay)
        { g_ms.trueHighOfDay=bid; g_ms.thdPrinted=true; }
     }
  }

//--- day-type confirmation at the end of the algorithm raid window ---
void Session_ConfirmDayType()
  {
   if(g_ms.dailyCycleType!=DCT_UNDETERMINED) return;
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   bool sydLowRaided =(g_ms.sydneyLow >0.0 && bid<g_ms.sydneyLow);
   bool sydHighRaided=(g_ms.sydneyHigh>0.0 && bid>g_ms.sydneyHigh);
   if(sydLowRaided)       g_ms.dailyCycleType=DCT_BULLISH;
   else if(sydHighRaided) g_ms.dailyCycleType=DCT_BEARISH;
  }

//--- reset session levels on the daily rollover (Gold 23:00 GMT / FX 22:00) ---
void Session_DailyReset()
  {
   g_ms.sydneyHigh=0; g_ms.sydneyLow=0;
   g_ms.asiaHigh=0;   g_ms.asiaLow=0;
   g_ms.londonHigh=0; g_ms.londonLow=0;
   g_ms.tHigh=0;      g_ms.tLow=0;
   g_ms.trueHighOfDay=0; g_ms.trueLowOfDay=0;
   g_ms.tldPrinted=false; g_ms.thdPrinted=false;
   g_ms.dailyCycleType=DCT_UNDETERMINED;
   g_ms.dailyOpenPrice=iOpen(_Symbol,PERIOD_D1,0);
  }

//==================================================================
// MODULE 4 - LIQUIDITY POOL TRACKER  (spec section 15)
//==================================================================
int Liq_FindByType(ENUM_LIQUIDITY_TYPE t)
  {
   for(int i=0;i<ArraySize(g_liquidity);i++)
      if(g_liquidity[i].type==t) return(i);
   return(-1);
  }
void Liq_Upsert(ENUM_LIQUIDITY_TYPE t,double price,string label)
  {
   if(price<=0.0) return;
   int i=Liq_FindByType(t);
   if(i<0)
     {
      i=ArraySize(g_liquidity);
      ArrayResize(g_liquidity,i+1);
      g_liquidity[i].type=t;
      g_liquidity[i].createdTime=TimeCurrent();
      g_liquidity[i].isGrabbed=false;
      g_liquidity[i].raidTime=0;
      g_liquidity[i].pipDisplacement=0;
      g_liquidity[i].estimatedLots=0;
     }
   g_liquidity[i].price=price;
   g_liquidity[i].label=label;
  }
void Liq_Add(ENUM_LIQUIDITY_TYPE t,double price,string label)
  {
   if(price<=0.0) return;
   int i=ArraySize(g_liquidity);
   ArrayResize(g_liquidity,i+1);
   g_liquidity[i].type=t;
   g_liquidity[i].price=price;
   g_liquidity[i].label=label;
   g_liquidity[i].createdTime=TimeCurrent();
   g_liquidity[i].isGrabbed=false;
   g_liquidity[i].raidTime=0;
   g_liquidity[i].pipDisplacement=0;
   g_liquidity[i].estimatedLots=0;
  }

//--- scan for equal highs / equal lows within tolerance on a TF ---
void Liq_ScanEqualHighsLows(const string symbol,ENUM_TIMEFRAMES tf)
  {
   int total=150;
   double h[],l[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true);
   if(CopyHigh(symbol,tf,0,total,h)<50 || CopyLow(symbol,tf,0,total,l)<50) return;
   total=MathMin(ArraySize(h),ArraySize(l));
   double shP[],slP[]; int shI[],slI[];
   int nH=CollectSwingHighs(h,total,InpPivotLen,6,shP,shI);
   int nL=CollectSwingLows (l,total,InpPivotLen,6,slP,slI);
   double tol=InpEqualTolPips*PipSize(symbol);
   if(nH>1 && MathAbs(shP[0]-shP[1])<=tol) Liq_Upsert(LIQ_EQUAL_HIGHS,MathMax(shP[0],shP[1]),"EQH");
   if(nL>1 && MathAbs(slP[0]-slP[1])<=tol) Liq_Upsert(LIQ_EQUAL_LOWS, MathMin(slP[0],slP[1]),"EQL");
  }

//--- round-number pools (e.g. Gold 1900, 1920) ---
void Liq_ScanRoundNumbers(const string symbol)
  {
   double bid=SymbolInfoDouble(symbol,SYMBOL_BID);
   if(bid<=0.0) return;
   double step=IsGoldSymbol(symbol)?10.0:0.0050;
   double below=MathFloor(bid/step)*step;
   double above=below+step;
   Liq_Upsert(LIQ_ROUND_NUMBER,(MathAbs(bid-below)<MathAbs(above-bid)?below:above),"RN");
  }

void LiquidityTracker_ScanAndUpdate(const string symbol)
  {
   Liq_Upsert(LIQ_SYDNEY_HIGH,g_ms.sydneyHigh,"SydH");
   Liq_Upsert(LIQ_SYDNEY_LOW, g_ms.sydneyLow, "SydL");
   Liq_Upsert(LIQ_ASIA_HIGH,  g_ms.asiaHigh,  "AsiaH");
   Liq_Upsert(LIQ_ASIA_LOW,   g_ms.asiaLow,   "AsiaL");
   Liq_Upsert(LIQ_LONDON_HIGH,g_ms.londonHigh,"LonH");
   Liq_Upsert(LIQ_LONDON_LOW, g_ms.londonLow, "LonL");
   Liq_Upsert(LIQ_PREV_DAY_HIGH,iHigh(symbol,PERIOD_D1,1),"PDH");
   Liq_Upsert(LIQ_PREV_DAY_LOW, iLow (symbol,PERIOD_D1,1),"PDL");
   Liq_Upsert(LIQ_WEEK_HIGH, iHigh(symbol,PERIOD_W1,0),"WH");
   Liq_Upsert(LIQ_WEEK_LOW,  iLow (symbol,PERIOD_W1,0),"WL");
   Liq_ScanEqualHighsLows(symbol,PERIOD_H1);
   Liq_ScanEqualHighsLows(symbol,PERIOD_M30);
   Liq_ScanRoundNumbers(symbol);
  }

//--- mark pools that have been raided (price traded through) ---
void LiquidityTracker_ScanRaids(const string symbol)
  {
   double bid=SymbolInfoDouble(symbol,SYMBOL_BID);
   if(bid<=0.0) return;
   double pip=PipSize(symbol);
   for(int i=0;i<ArraySize(g_liquidity);i++)
     {
      if(g_liquidity[i].isGrabbed) continue;
      bool isHigh=(g_liquidity[i].type==LIQ_EQUAL_HIGHS || g_liquidity[i].type==LIQ_SYDNEY_HIGH ||
                   g_liquidity[i].type==LIQ_ASIA_HIGH   || g_liquidity[i].type==LIQ_LONDON_HIGH ||
                   g_liquidity[i].type==LIQ_PREV_DAY_HIGH|| g_liquidity[i].type==LIQ_WEEK_HIGH   ||
                   g_liquidity[i].type==LIQ_TRENDLINE_HIGH);
      bool raided=isHigh ? (bid>g_liquidity[i].price+pip*0.5)
                         : (bid<g_liquidity[i].price-pip*0.5);
      if(raided)
        {
         g_liquidity[i].isGrabbed=true;
         g_liquidity[i].raidTime =TimeCurrent();
        }
     }
  }

//--- is there INCOMING (un-grabbed) liquidity between price and the POI? ---
bool Liq_HasIncomingToPOI(const POI &poi)
  {
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   for(int i=0;i<ArraySize(g_liquidity);i++)
     {
      if(g_liquidity[i].isGrabbed) continue;
      double p=g_liquidity[i].price;
      if(p<=0.0) continue;
      if(poi.type==POI_DEMAND)
        { if(p<=bid && p>=poi.priceLow) return(true); }   // un-grabbed lows feeding down to demand
      else if(poi.type==POI_SUPPLY)
        { if(p>=bid && p<=poi.priceHigh) return(true); }   // un-grabbed highs feeding up to supply
     }
   return(false);
  }

//--- is the POI candle sitting directly on equal highs/lows (stop cluster)? ---
bool Liq_POIOnEqualHL(const POI &poi)
  {
   double tol=InpEqualTolPips*PipSizeC();
   for(int i=0;i<ArraySize(g_liquidity);i++)
     {
      if(g_liquidity[i].type==LIQ_EQUAL_LOWS && poi.type==POI_DEMAND)
         if(MathAbs(g_liquidity[i].price-poi.priceLow)<=tol) return(true);
      if(g_liquidity[i].type==LIQ_EQUAL_HIGHS && poi.type==POI_SUPPLY)
         if(MathAbs(g_liquidity[i].price-poi.priceHigh)<=tol) return(true);
     }
   return(false);
  }


//==================================================================
// MODULE 5 - POI VALIDATION ENGINE  (spec section 8)
// Identifies the institutional zone and validates all 4 criteria.
// Any single failure => POI invalid => no entry.
//==================================================================

//--- Flip zone: the first reaction cluster (visible S/R) that retail watches.
//  The true POI must be BELOW it (demand) / ABOVE it (supply).
double POI_FindFlipZone(const string symbol,ENUM_TIMEFRAMES tf,ENUM_POI_TYPE type)
  {
   int total=200;
   double h[],l[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true);
   if(CopyHigh(symbol,tf,0,total,h)<50 || CopyLow(symbol,tf,0,total,l)<50) return(0.0);
   total=MathMin(ArraySize(h),ArraySize(l));
   double shP[],slP[]; int shI[],slI[];
   int nH=CollectSwingHighs(h,total,InpPivotLen,6,shP,shI);
   int nL=CollectSwingLows (l,total,InpPivotLen,6,slP,slI);
   // demand side: most recent swing low above the true POI = flip support
   if(type==POI_DEMAND) return(nL>0?slP[0]:0.0);
   return(nH>0?shP[0]:0.0);
  }

//--- Inducement filter (Fib 61.8%-70.5% of the active impulse) ---
bool POI_IsInducementZone(double currentPrice,double impHigh,double impLow,ENUM_POI_TYPE type)
  {
   if(impHigh<=impLow) return(false);
   double range=impHigh-impLow;
   if(type==POI_DEMAND)
     {
      double f618=impLow+range*InpFib618;
      double f705=impLow+range*InpFib705;
      return(currentPrice>=f618 && currentPrice<=f705);
     }
   double f618=impHigh-range*InpFib618;
   double f705=impHigh-range*InpFib705;
   return(currentPrice<=f618 && currentPrice>=f705);
  }

//--- Identify a candidate POI on the zone-identification TF (M30 by default).
//  Demand = last down-close candle before the up-impulse that caused a BOS.
//  Supply = last up-close   candle before the down-impulse that caused a BOS.
bool POI_Identify(const string symbol,ENUM_BIAS htfBias,POI &poi)
  {
   ENUM_TIMEFRAMES tf=PERIOD_M30;
   int total=200;
   double o[],h[],l[],c[];
   ArraySetAsSeries(o,true); ArraySetAsSeries(h,true);
   ArraySetAsSeries(l,true); ArraySetAsSeries(c,true);
   if(CopyOpen(symbol,tf,0,total,o)<60 || CopyHigh(symbol,tf,0,total,h)<60 ||
      CopyLow(symbol,tf,0,total,l)<60 || CopyClose(symbol,tf,0,total,c)<60) return(false);
   total=MathMin(ArraySize(o),MathMin(ArraySize(h),MathMin(ArraySize(l),ArraySize(c))));

   double atr=ATRtf(symbol,tf,14,1);
   if(atr<=0.0) return(false);

   ENUM_POI_TYPE want=(htfBias==BIAS_BULLISH?POI_DEMAND:(htfBias==BIAS_BEARISH?POI_SUPPLY:POI_NONE));
   if(want==POI_NONE) return(false);

   // walk from recent->older looking for the origin candle of the last impulse
   for(int i=3;i<total-3;i++)
     {
      if(want==POI_DEMAND)
        {
         // up-impulse: candle i-1 strong bullish body that broke prior high
         double body=c[i-1]-o[i-1];
         bool impulse=(body>atr*InpImpulseAtrMult);
         bool brokeHigh=(h[i-1]>h[i]);
         bool originDown=(c[i]<o[i]); // last down candle before impulse
         if(impulse && brokeHigh && originDown)
           {
            poi.priceHigh=MathMax(o[i],c[i]);
            poi.priceLow =l[i];
            poi.type     =POI_DEMAND;
            poi.originTimeframe=tf;
            poi.identifiedTime=TimeCurrent();
            poi.isActive=true;
            return(true);
           }
        }
      else // POI_SUPPLY
        {
         double body=o[i-1]-c[i-1];
         bool impulse=(body>atr*InpImpulseAtrMult);
         bool brokeLow=(l[i-1]<l[i]);
         bool originUp=(c[i]>o[i]);
         if(impulse && brokeLow && originUp)
           {
            poi.priceHigh=h[i];
            poi.priceLow =MathMin(o[i],c[i]);
            poi.type     =POI_SUPPLY;
            poi.originTimeframe=tf;
            poi.identifiedTime=TimeCurrent();
            poi.isActive=true;
            return(true);
           }
        }
     }
   return(false);
  }

//--- Precision sub-zone ("last liquidity left of POI"): refine on refinement TF ---
double POI_FindPrecisionLevel(const string symbol,POI &poi)
  {
   ENUM_TIMEFRAMES tf=g_refinePeriod;
   int total=300;
   double h[],l[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true);
   if(CopyHigh(symbol,tf,0,total,h)<60 || CopyLow(symbol,tf,0,total,l)<60)
      return(poi.type==POI_DEMAND?poi.priceLow:poi.priceHigh);
   total=MathMin(ArraySize(h),ArraySize(l));
   double shP[],slP[]; int shI[],slI[];
   // inside the POI band, find the last grab level
   if(poi.type==POI_DEMAND)
     {
      int nL=CollectSwingLows(l,total,InpPivotLen,12,slP,slI);
      for(int k=0;k<nL;k++)
         if(slP[k]>=poi.priceLow-PipSize(symbol) && slP[k]<=poi.priceHigh)
            return(slP[k]);
      return(poi.priceLow);
     }
   int nH=CollectSwingHighs(h,total,InpPivotLen,12,shP,shI);
   for(int k=0;k<nH;k++)
      if(shP[k]<=poi.priceHigh+PipSize(symbol) && shP[k]>=poi.priceLow)
         return(shP[k]);
   return(poi.priceHigh);
  }

//--- last-zone-before-BOS check (criterion 1) ---
bool POI_IsLastZoneBeforeBOS(const POI &poi)
  {
   double bos=g_tf[g_entryTFIdx].lastBOSPrice;
   if(bos<=0.0) return(true); // no recorded BOS yet -> don't hard-fail on c1
   if(poi.type==POI_DEMAND) return(poi.priceLow<bos);
   return(poi.priceHigh>bos);
  }

//--- below/above flip zone (criterion 3) ---
bool POI_IsBeyondFlipZone(const POI &poi)
  {
   double flip=poi.flipZonePrice;
   if(flip<=0.0) return(true);
   double tol=InpFlipZoneTolerance*PipSizeC();
   if(poi.type==POI_DEMAND) return(poi.priceHigh < flip+tol); // demand below flip support
   return(poi.priceLow > flip-tol);                          // supply above flip resistance
  }

//--- full POI validation against all 4 criteria ---
bool POIEngine_Validate(POI &poi)
  {
   if(!poi.isActive){ poi.isValid=false; return(false); }

   poi.flipZonePrice=POI_FindFlipZone(_Symbol,poi.originTimeframe,poi.type);
   poi.precisionLevel=POI_FindPrecisionLevel(_Symbol,poi);
   poi.refinedTimeframe=g_refinePeriod;

   // C1 - last sell/buy zone that caused prior external BOS
   poi.c1_lastSellBuyZone=POI_IsLastZoneBeforeBOS(poi);

   // C2 - free of liquidity (not on EQH/EQL) AND incoming liquidity present
   bool freeOfLiquidity=!Liq_POIOnEqualHL(poi);
   bool incoming=Liq_HasIncomingToPOI(poi);
   poi.c2_freeLiquidityIncoming=freeOfLiquidity && incoming;

   // C3 - below flip zone (demand) / above (supply), and NOT an inducement reaction
   double impHigh=g_tf[g_entryTFIdx].externalHigh;
   double impLow =g_tf[g_entryTFIdx].externalLow;
   double bid=SymbolInfoDouble(_Symbol,SYMBOL_BID);
   bool inducement=POI_IsInducementZone(bid,impHigh,impLow,poi.type);
   poi.c3_belowFlipZone=POI_IsBeyondFlipZone(poi) && !inducement;

   // C4 - precision sub-zone identified
   poi.c4_precisionLeft=(poi.precisionLevel>0.0);

   poi.isValid=poi.c1_lastSellBuyZone && poi.c2_freeLiquidityIncoming &&
               poi.c3_belowFlipZone && poi.c4_precisionLeft;

   if(!InpRequireAllCriteria)
      poi.isValid=poi.c3_belowFlipZone && poi.c4_precisionLeft; // relaxed mode

   return(poi.isValid);
  }

//==================================================================
// MODULE 6 - ORDER FLOW SHIFT DETECTOR  (spec section 9)
// Three sequential shifts required for full entry.
//==================================================================

//--- FU candle on the precision TF: wick through precision level, close
//  opposite, close within/through prior candle body (spec section 20). ---
bool OFB_FUCandleDetected(ENUM_POI_TYPE type,double precisionLevel)
  {
   ENUM_TIMEFRAMES tf=g_refinePeriod;
   double o[],h[],l[],c[];
   ArraySetAsSeries(o,true); ArraySetAsSeries(h,true);
   ArraySetAsSeries(l,true); ArraySetAsSeries(c,true);
   if(CopyOpen(_Symbol,tf,0,4,o)<3 || CopyHigh(_Symbol,tf,0,4,h)<3 ||
      CopyLow(_Symbol,tf,0,4,l)<3 || CopyClose(_Symbol,tf,0,4,c)<3) return(false);
   // evaluate the last CLOSED candle (index 1)
   int i=1;
   if(type==POI_DEMAND)
     {
      bool wickThrough=(l[i]<precisionLevel);
      bool closeUp    =(c[i]>o[i]);
      bool closeBack  =(c[i]>precisionLevel);
      bool intoPrior  =(c[i]>=MathMin(o[i+1],c[i+1]));
      return(wickThrough && closeUp && closeBack && intoPrior);
     }
   if(type==POI_SUPPLY)
     {
      bool wickThrough=(h[i]>precisionLevel);
      bool closeDn    =(c[i]<o[i]);
      bool closeBack  =(c[i]<precisionLevel);
      bool intoPrior  =(c[i]<=MathMax(o[i+1],c[i+1]));
      return(wickThrough && closeDn && closeBack && intoPrior);
     }
   return(false);
  }

//--- Shift 1: external OFB - last opposing zone broken by an impulsive body ---
bool OFB_DetectExternal(ENUM_POI_TYPE type)
  {
   ENUM_TIMEFRAMES tf=g_entryPeriod;
   double o[],c[];
   ArraySetAsSeries(o,true); ArraySetAsSeries(c,true);
   if(CopyOpen(_Symbol,tf,0,4,o)<3 || CopyClose(_Symbol,tf,0,4,c)<3) return(false);
   double atr=ATRtf(_Symbol,tf,14,1);
   if(atr<=0.0) return(false);
   double body=MathAbs(c[1]-o[1]);
   bool impulsive=(body>=atr*0.8);
   if(type==POI_DEMAND) return(impulsive && c[1]>o[1] && c[1]>g_tf[g_entryTFIdx].prevSwingHigh && g_tf[g_entryTFIdx].prevSwingHigh>0);
   return(impulsive && c[1]<o[1] && c[1]<g_tf[g_entryTFIdx].prevSwingLow && g_tf[g_entryTFIdx].prevSwingLow>0);
  }

//--- Shift 2: internal OFB - corrective leg's own structure breaks
//  (bullish: first higher low; bearish: first lower high) ---
bool OFB_DetectInternal(ENUM_POI_TYPE type)
  {
   ENUM_TIMEFRAMES tf=g_refinePeriod;
   int total=120;
   double h[],l[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true);
   if(CopyHigh(_Symbol,tf,0,total,h)<40 || CopyLow(_Symbol,tf,0,total,l)<40) return(false);
   total=MathMin(ArraySize(h),ArraySize(l));
   double shP[],slP[]; int shI[],slI[];
   int nH=CollectSwingHighs(h,total,InpPivotLen,4,shP,shI);
   int nL=CollectSwingLows (l,total,InpPivotLen,4,slP,slI);
   if(type==POI_DEMAND) return(nL>1 && slP[0]>slP[1]); // higher low formed
   return(nH>1 && shP[0]<shP[1]);                       // lower high formed
  }

//--- Shift 3: final OFB - break of the last key structural level on refine TF ---
bool OFB_DetectFinal(ENUM_POI_TYPE type)
  {
   ENUM_TIMEFRAMES tf=g_refinePeriod;
   int total=120;
   double h[],l[],c[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true); ArraySetAsSeries(c,true);
   if(CopyHigh(_Symbol,tf,0,total,h)<40 || CopyLow(_Symbol,tf,0,total,l)<40 ||
      CopyClose(_Symbol,tf,0,total,c)<40) return(false);
   total=MathMin(ArraySize(h),MathMin(ArraySize(l),ArraySize(c)));
   double shP[],slP[]; int shI[],slI[];
   if(type==POI_DEMAND)
     {
      int nH=CollectSwingHighs(h,total,InpPivotLen,4,shP,shI);
      return(nH>0 && c[1]>shP[0]); // broke last lower-high on refine TF (closed bar)
     }
   int nL=CollectSwingLows(l,total,InpPivotLen,4,slP,slI);
   return(nL>0 && c[1]<slP[0]);
  }

ENUM_OFB_TYPE OFBDetector_CheckShifts(ENUM_POI_TYPE type)
  {
   if(type==POI_NONE) return(OFB_NONE);
   bool s1=OFB_DetectExternal(type);
   if(!s1) return(OFB_NONE);
   bool s2=OFB_DetectInternal(type);
   if(!s2) return(OFB_EXTERNAL);
   bool s3=OFB_DetectFinal(type);
   if(!s3) return(OFB_INTERNAL);
   return(OFB_FINAL);
  }


//==================================================================
// MODULE 7 - CORRELATION & MULTI-ASSET FILTER  (spec section 13)
//==================================================================

//--- compute a quick structural bias for an external symbol (D1/H4 swings) ---
ENUM_BIAS Corr_SymbolBias(const string symbol)
  {
   if(symbol=="" || !SymbolSelect(symbol,true)) return(BIAS_NEUTRAL);
   double h[],l[];
   ArraySetAsSeries(h,true); ArraySetAsSeries(l,true);
   int total=150;
   if(CopyHigh(symbol,PERIOD_H4,0,total,h)<40 || CopyLow(symbol,PERIOD_H4,0,total,l)<40)
      return(BIAS_NEUTRAL);
   total=MathMin(ArraySize(h),ArraySize(l));
   double shP[],slP[]; int shI[],slI[];
   int nH=CollectSwingHighs(h,total,InpPivotLen,4,shP,shI);
   int nL=CollectSwingLows (l,total,InpPivotLen,4,slP,slI);
   bool hh=(nH>1 && shP[0]>shP[1]);
   bool hl=(nL>1 && slP[0]>slP[1]);
   bool lh=(nH>1 && shP[0]<shP[1]);
   bool ll=(nL>1 && slP[0]<slP[1]);
   if(hh && hl)      return(BIAS_BULLISH);
   if(lh && ll)      return(BIAS_BEARISH);
   return(BIAS_NEUTRAL);
  }

void Corr_Update()
  {
   if(!InpEnableCorrelation) return;
   g_ms.dxyBias      =Corr_SymbolBias(InpDXYSymbol);
   g_ms.eurusdBias   =Corr_SymbolBias(InpEURUSDSymbol);
   g_ms.us30Bias     =Corr_SymbolBias(InpUS30Symbol);
   g_ms.yenBasketBias=Corr_SymbolBias(InpYenBasketSymbol);
  }

bool CorrelationFilter_Check(ENUM_POI_TYPE tradeDirection)
  {
   if(!InpEnableCorrelation) return(true);
   if(tradeDirection==POI_NONE) return(false);

   // DXY: a dollar-weakness trade (gold/EUR buy) needs DXY bearish-or-neutral.
   // If DXY contradicts (bullish when we need weakness, or vice versa) -> block.
   int dxyReq=(tradeDirection==POI_DEMAND)?-1:1;   // required DXY direction
   if(g_ms.dxyBias!=BIAS_NEUTRAL && (int)g_ms.dxyBias==-dxyReq)
     {
      g_entryBlock="CORR:DXY contradicts";
      return(false);
     }

   // EURUSD (gold proxy): if buying gold while EURUSD bearish and not stabilised -> wait.
   if(IsGoldSymbol(_Symbol))
     {
      if(g_ms.eurusdBias==BIAS_BEARISH && tradeDirection==POI_DEMAND)
        {
         g_entryBlock="CORR:EURUSD not stabilised";
         return(false);
        }
     }

   // Yen basket: shorting a yen pair while basket bearish = fighting flow.
   if(StringFind(_Symbol,"JPY")>=0)
     {
      if(g_ms.yenBasketBias==BIAS_BEARISH && tradeDirection==POI_SUPPLY)
        {
         g_entryBlock="CORR:Yen basket bearish";
         return(false);
        }
     }

   // US30 bullish + yen short -> advisory caution (not a hard block).
   return(true);
  }

//==================================================================
// MODULE 8 - RISK MANAGEMENT  (spec section 12)
//==================================================================
double Risk_ComputeLots(double accountBalance,double riskPct,double stopPips,const string symbol)
  {
   double riskUSD=accountBalance*(riskPct/100.0);
   double pipValue=MoneyPerPipPerLot(symbol);
   if(pipValue<=0.0 || stopPips<=0.0) return(SymbolInfoDouble(symbol,SYMBOL_VOLUME_MIN));
   double lots=riskUSD/(stopPips*pipValue);
   return(NormalizeLot(symbol,lots));
  }

//--- current total open risk as a % of balance (sum of |entry-SL| risk) ---
double Risk_GetTotalOpenRiskPct()
  {
   double bal=gAccount.Balance();
   if(bal<=0.0) return(0.0);
   double totalRiskUSD=0.0;
   for(int q=PositionsTotal()-1;q>=0;q--)
     {
      ulong tk=PositionGetTicket(q);
      if(tk==0) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=(long)InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;
      double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      double sl   =PositionGetDouble(POSITION_SL);
      double vol  =PositionGetDouble(POSITION_VOLUME);
      if(sl<=0.0) continue;
      double slPips=MathAbs(entry-sl)/PipSizeC();
      totalRiskUSD+=slPips*MoneyPerPipPerLot(_Symbol)*vol;
     }
   return(totalRiskUSD/bal*100.0);
  }

bool Risk_TotalRiskOK(double newLots,double newStopPips,const string symbol)
  {
   double bal=gAccount.Balance();
   if(bal<=0.0) return(false);
   double existing=Risk_GetTotalOpenRiskPct();
   double newRiskUSD=newStopPips*MoneyPerPipPerLot(symbol)*newLots;
   double newRiskPct=newRiskUSD/bal*100.0;
   return((existing+newRiskPct)<=InpMaxTotalRisk);
  }

//--- equity guards (daily/weekly loss, consecutive losses, revenge) ---
void Risk_CheckEquityGuards(double dailyPnL,double weeklyPnL,int consecutiveLosses,
                            bool &haltTrading,bool &reduceSizing)
  {
   haltTrading=false; reduceSizing=false;
   double bal=gAccount.Balance();
   if(bal<=0.0) return;

   if(dailyPnL<=-(bal*InpDailyLossPct/100.0))
     {
      haltTrading=true;
      Print("snXper: DAILY LOSS LIMIT HIT. Session halted.");
      return;
     }
   if(consecutiveLosses>=3)
     {
      haltTrading=true;
      Print("snXper: 3 CONSECUTIVE STOPS. Do NOT re-enter. Re-assess structure.");
      return;
     }
   if(g_lastStopTime>0 && (TimeCurrent()-g_lastStopTime)<600 && !g_chk.allPass())
     {
      haltTrading=true;
      Print("snXper: REVENGE TRADE BLOCKED. Complete full checklist first.");
      return;
     }
   if(weeklyPnL<=-(bal*InpWeeklyLossPct/100.0))
     {
      reduceSizing=true;
      Print("snXper: WEEKLY LOSS LIMIT. Sizing reduced to 50%.");
     }
  }


//==================================================================
// MODULE 9 - AUDIT & LOGGING  (spec section 16)
//==================================================================
void Audit_WriteHeaderIfNew()
  {
   if(!InpLogAllTrades) return;
   if(FileIsExist(InpLogFile,FILE_COMMON)) return;
   int fh=FileOpen(InpLogFile,FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_COMMON,',');
   if(fh==INVALID_HANDLE) return;
   FileWrite(fh,"trade_id","date_time","symbol","direction","lots","risk_pct",
             "entry_price","stop_price","stop_pips","tp1_price","tp2_price","hard_tp_set",
             "exit_price","pnl_pips","pnl_usd","result","entry_type","steps_followed",
             "failure_step","structure_correct","poi_valid","3shift_complete","notes");
   FileClose(fh);
  }

void AuditLogger_Log(const TradeRecord &rec)
  {
   if(!InpLogAllTrades) return;
   Audit_WriteHeaderIfNew();
   int fh=FileOpen(InpLogFile,FILE_READ|FILE_WRITE|FILE_CSV|FILE_ANSI|FILE_COMMON,',');
   if(fh==INVALID_HANDLE) return;
   FileSeek(fh,0,SEEK_END);
   string result=(rec.pnlUSD>0.0?"WIN":(rec.pnlUSD<0.0?"LOSS":"BE"));
   FileWrite(fh,
             (string)rec.ticketId,
             TimeToString(rec.openTime,TIME_DATE|TIME_MINUTES),
             rec.symbol,
             (rec.direction==1?"LONG":"SHORT"),
             DoubleToString(rec.lots,2),
             DoubleToString(rec.riskPct,2),
             DoubleToString(rec.entryPrice,_Digits),
             DoubleToString(rec.stopLoss,_Digits),
             DoubleToString(rec.stopLossPips,1),
             DoubleToString(rec.tp1,_Digits),
             DoubleToString(rec.tp2,_Digits),
             (rec.hardTP>0.0?"TRUE":"FALSE"),
             DoubleToString(rec.exitPrice,_Digits),
             DoubleToString(rec.pnlPips,1),
             DoubleToString(rec.pnlUSD,2),
             result,
             (rec.entryType==ENTRY_REFINED?"REFINED":"AGGRESSIVE"),
             (rec.stepsFollowed?"TRUE":"FALSE"),
             rec.failureStep,
             (rec.structureCorrect?"TRUE":"FALSE"),
             (rec.poiValid?"TRUE":"FALSE"),
             (rec.threeShiftComplete?"TRUE":"FALSE"),
             rec.notes);
   FileClose(fh);
   g_tradesLogged++;
  }

//==================================================================
// MODULE 10 - EXECUTION  (spec section 10)
//==================================================================
double Exec_ComputeStop(const POI &poi,int direction,bool nearClose)
  {
   double buffer=PipSizeC()*1.5;
   double spreadBuffer=nearClose?(GOLD_SPREAD_BUFFER_PIPS*PipSizeC()):0.0;
   if(direction==1) return(poi.precisionLevel-buffer-spreadBuffer);
   return(poi.precisionLevel+buffer+spreadBuffer);
  }

//--- TP1 = prior swing high (buy) / low (sell) on entry TF ---
double Exec_ComputeTP1(int direction)
  {
   if(direction==1)
     {
      double v=g_tf[g_entryTFIdx].lastSwingHigh;
      return(v>0.0?v:0.0);
     }
   double v=g_tf[g_entryTFIdx].lastSwingLow;
   return(v>0.0?v:0.0);
  }
//--- TP2 = next external structure on HTF (H4/D1) ---
double Exec_ComputeTP2(int direction)
  {
   if(direction==1) return(g_tf[TF_IDX_D1].externalHigh>0.0?g_tf[TF_IDX_D1].externalHigh:g_tf[TF_IDX_H4].externalHigh);
   return(g_tf[TF_IDX_D1].externalLow>0.0?g_tf[TF_IDX_D1].externalLow:g_tf[TF_IDX_H4].externalLow);
  }
double Exec_ComputeHardTP(double entry,int direction,double pips)
  {
   double d=pips*PipSizeC();
   return(direction==1?entry+d:entry-d);
  }

void Execution_AttemptEntry()
  {
   g_chk.step7_hardTPSet=false;

   // Gate 1: phase must be PHASE_3
   if(g_ms.phase!=PHASE_3){ g_entryBlock="phase!=3"; return; }
   // Gate 2: all checklist hard gates pass
   if(!g_chk.allPass()){ g_entryBlock="checklist"; return; }
   // Gate 3: dead zone
   if(InpEnforceDeadZone && Session_IsDeadZone(_Symbol)){ g_entryBlock="dead zone"; return; }
   // Gate 3b: NY-cross-only filter (optional)
   if(InpRequireNYCross && g_ms.dailyCycleState!=DC_NY_CROSS_RAID){ g_entryBlock="not NY cross"; return; }
   // Gate 4: news (handled via checklist flag; advisory here)
   if(!g_chk.step8_noImmediateNews){ g_entryBlock="news"; return; }
   // Position caps
   if(CountOwnPositions()>=InpMaxPositions){ g_entryBlock="max positions"; return; }
   if(!TradingEnabled()){ g_entryBlock="trading disabled"; return; }
   if(!SpreadOK()){ g_entryBlock="spread"; return; }

   POI poi=g_ms.activePOI;
   int dir=(poi.type==POI_DEMAND?1:(poi.type==POI_SUPPLY?-1:0));
   if(dir==0){ g_entryBlock="no POI dir"; return; }

   bool nearClose=Session_IsNearClose(_Symbol);
   double entryPrice=(dir==1?SymbolInfoDouble(_Symbol,SYMBOL_ASK):SymbolInfoDouble(_Symbol,SYMBOL_BID));
   double stopPrice =Exec_ComputeStop(poi,dir,nearClose);
   double stopPips  =MathAbs(entryPrice-stopPrice)/PipSizeC();
   if(stopPips<=0.0){ g_entryBlock="bad stop"; return; }

   // Gate 6: stop must not exceed refined max for gold
   double riskPct=(g_reduceSizing?InpRiskPct*0.5:InpRiskPct);
   ENUM_ENTRY_TYPE etype=ENTRY_REFINED;
   if(IsGoldSymbol(_Symbol) && stopPips>InpGoldStopMax)
     {
      etype=ENTRY_AGGRESSIVE;
      riskPct*=InpAggressiveSizeMult;
      // aggressive entries only allowed when not requiring 3 shifts strictly
      if(InpRequire3Shifts){ g_entryBlock="gold stop too wide"; return; }
     }

   // counter-trend cap
   ENUM_BIAS htf=HTF_Bias();
   bool counterTrend=((dir==1 && htf==BIAS_BEARISH) || (dir==-1 && htf==BIAS_BULLISH));
   if(counterTrend) riskPct=MathMin(riskPct,InpCounterRiskPct);

   double lots=Risk_ComputeLots(gAccount.Balance(),riskPct,stopPips,_Symbol);
   if(lots<=0.0){ g_entryBlock="lots=0"; return; }

   // Gate 7: total open risk
   if(!Risk_TotalRiskOK(lots,stopPips,_Symbol)){ g_entryBlock="total risk>3%"; return; }
   if(!MarginOK(dir,lots,entryPrice)){ g_entryBlock="margin"; return; }

   double tp1=Exec_ComputeTP1(dir);
   double tp2=Exec_ComputeTP2(dir);
   double hardTP=(nearClose||InpAutoHardTP)?Exec_ComputeHardTP(entryPrice,dir,InpHardTPPips):0.0;
   if(nearClose && hardTP<=0.0){ g_entryBlock="needs hard TP near close"; return; }

   // initial order TP: use TP1 if sensible, else hard TP
   double orderTP=0.0;
   if(dir==1)  orderTP=(tp1>entryPrice?tp1:(hardTP>0?hardTP:0.0));
   else        orderTP=(tp1>0 && tp1<entryPrice?tp1:(hardTP>0?hardTP:0.0));

   // ensure stop respects broker minimum distance
   double minDist=MinStopDist(_Symbol);
   if(MathAbs(entryPrice-stopPrice)<minDist)
      stopPrice=(dir==1?entryPrice-minDist:entryPrice+minDist);

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpDeviation);
   bool ok=false;
   if(dir==1) ok=trade.Buy(lots,_Symbol,0.0,NormPrice(stopPrice),NormPrice(orderTP),"snXper");
   else       ok=trade.Sell(lots,_Symbol,0.0,NormPrice(stopPrice),NormPrice(orderTP),"snXper");

   if(!ok)
     {
      g_entryBlock=StringFormat("order err %d",trade.ResultRetcode());
      return;
     }

   // resolve the actual POSITION ticket (position id) for tracking
   ulong posTicket=trade.ResultOrder();
   for(int q=PositionsTotal()-1;q>=0;q--)
     {
      ulong tk=PositionGetTicket(q);
      if(tk==0) continue;
      if(PositionGetInteger(POSITION_MAGIC)==(long)InpMagic &&
         PositionGetString(POSITION_SYMBOL)==_Symbol)
        { posTicket=tk; break; }
     }

   // populate trade record
   g_active.ticketId    =posTicket;
   g_active.symbol      =_Symbol;
   g_active.direction   =dir;
   g_active.entryPrice  =trade.ResultPrice()>0?trade.ResultPrice():entryPrice;
   g_active.stopLoss    =stopPrice;
   g_active.stopLossPips=stopPips;
   g_active.tp1         =tp1;
   g_active.tp2         =tp2;
   g_active.hardTP      =hardTP;
   g_active.lots        =lots;
   g_active.riskPct     =riskPct;
   g_active.riskUSD     =stopPips*MoneyPerPipPerLot(_Symbol)*lots;
   g_active.rRatio      =(tp1>0.0?MathAbs(tp1-g_active.entryPrice)/MathMax(MathAbs(g_active.entryPrice-stopPrice),1e-9):0.0);
   g_active.entryType   =etype;
   g_active.state       =TS_OPEN_INITIAL;
   g_active.openTime    =TimeCurrent();
   g_active.stepsFollowed=g_chk.allPass();
   g_active.poiValid    =poi.isValid;
   g_active.threeShiftComplete=(g_chk.step5_ofb3_final);
   g_active.structureCorrect=true;
   g_active.notes       =StringFormat("phase3 entry; cycle=%d",(int)g_ms.dailyCycleState);
   g_active.failureStep ="";

   g_ms.tradeState=TS_OPEN_INITIAL;
   g_tf[g_entryTFIdx].currentPhase=PHASE_4;
   g_entryBlock="-";
   g_lastEntryBar=iTime(_Symbol,g_entryPeriod,0);
   PrintFormat("snXper ENTRY %s lots=%.2f SL=%.5f stopPips=%.1f type=%s",
               (dir==1?"BUY":"SELL"),lots,stopPrice,stopPips,(etype==ENTRY_REFINED?"REFINED":"AGGR"));
  }

//==================================================================
// MODULE 11 - EXIT & POSITION MANAGEMENT  (spec section 11)
//==================================================================
void Mgmt_ClosePartial(ulong ticket,double pct)
  {
   if(!posinfo.SelectByTicket(ticket)) return;
   double vol=posinfo.Volume();
   double closeVol=NormalizeLot(_Symbol,vol*pct/100.0);
   if(closeVol<=0.0) return;
   if(closeVol>=vol) closeVol=vol;
   trade.PositionClosePartial(ticket,closeVol);
  }
void Mgmt_MoveStopToEntry(ulong ticket)
  {
   if(!posinfo.SelectByTicket(ticket)) return;
   double entry=posinfo.PriceOpen();
   double tp   =posinfo.TakeProfit();
   trade.PositionModify(ticket,NormPrice(entry),NormPrice(tp));
  }

void Management_OnPosition()
  {
   for(int q=PositionsTotal()-1;q>=0;q--)
     {
      ulong tk=PositionGetTicket(q);
      if(tk==0) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=(long)InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL)!=_Symbol) continue;

      int dir=(PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY?1:-1);
      double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      double sl   =PositionGetDouble(POSITION_SL);
      double bid  =SymbolInfoDouble(_Symbol,SYMBOL_BID);
      double ask  =SymbolInfoDouble(_Symbol,SYMBOL_ASK);
      double px   =(dir==1?bid:ask);

      // HARD EXIT: HTF external structure broken against the trade
      if(HTFLandmarkBrokenAgainst(dir))
        {
         trade.PositionClose(tk);
         continue;
        }

      // TP1 partial + move to break-even (once, while still full size near TP1)
      double tp1=g_active.tp1;
      if(g_active.ticketId==tk && g_active.state==TS_OPEN_INITIAL && tp1>0.0)
        {
         bool tp1Hit=(dir==1?(bid>=tp1):(ask<=tp1));
         if(tp1Hit)
           {
            Mgmt_ClosePartial(tk,50.0);
            Mgmt_MoveStopToEntry(tk);
            g_active.state=TS_OPEN_RUNNER;
            g_ms.tradeState=TS_OPEN_RUNNER;
            continue;
           }
        }

      // Runner: trail to last confirmed structure; widen for gold close window
      if(g_active.ticketId==tk && (g_active.state==TS_OPEN_RUNNER || g_active.state==TS_BREAK_EVEN))
        {
         double trail=(dir==1?g_tf[g_entryTFIdx].lastSwingLow:g_tf[g_entryTFIdx].lastSwingHigh);
         if(trail>0.0)
           {
            double buf=PipSizeC()*1.5;
            if(Session_IsNearClose(_Symbol)) buf+=GOLD_SPREAD_BUFFER_PIPS*PipSizeC();
            double newSL=(dir==1?trail-buf:trail+buf);
            bool improve=(dir==1?(newSL>sl && newSL<px):(newSL<sl && newSL>px));
            if(improve) trade.PositionModify(tk,NormPrice(newSL),PositionGetDouble(POSITION_TP));
           }
        }
     }
  }

//--- detect a closed position to finalise audit + consec-loss tracking ---
void Management_OnTradeClose()
  {
   if(g_active.ticketId==0) return;
   if(posinfo.SelectByTicket(g_active.ticketId)) return; // still open
   // position no longer exists -> closed; reconstruct from history
   if(!HistorySelectByPosition(g_active.ticketId)) { g_active.ticketId=0; return; }
   double pnl=0.0,exitPx=0.0; datetime ct=0;
   int deals=HistoryDealsTotal();
   for(int i=0;i<deals;i++)
     {
      ulong dt=HistoryDealGetTicket(i);
      if(dt==0) continue;
      pnl+=HistoryDealGetDouble(dt,DEAL_PROFIT)+HistoryDealGetDouble(dt,DEAL_SWAP)+HistoryDealGetDouble(dt,DEAL_COMMISSION);
      if(HistoryDealGetInteger(dt,DEAL_ENTRY)==DEAL_ENTRY_OUT)
        { exitPx=HistoryDealGetDouble(dt,DEAL_PRICE); ct=(datetime)HistoryDealGetInteger(dt,DEAL_TIME); }
     }
   g_active.exitPrice=exitPx;
   g_active.closeTime=(ct>0?ct:TimeCurrent());
   g_active.pnlUSD=pnl;
   g_active.pnlPips=(g_active.entryPrice>0.0 && exitPx>0.0)?
                    ((exitPx-g_active.entryPrice)/PipSizeC())*g_active.direction:0.0;
   g_active.state=(pnl>0.0?TS_CLOSED_WIN:(pnl<0.0?TS_CLOSED_LOSS:TS_CLOSED_BREAKEVEN));

   g_dailyPnL +=pnl;
   g_weeklyPnL+=pnl;
   if(pnl<0.0){ g_consecLosses++; g_lastStopTime=TimeCurrent(); }
   else if(pnl>0.0) g_consecLosses=0;

   AuditLogger_Log(g_active);
   g_ms.tradeState=TS_IDLE;
   g_active.ticketId=0;
  }


//==================================================================
// PROCESS CHECKLIST BUILDER  (spec section 3 / 18)
//==================================================================
void BuildChecklist(ENUM_OFB_TYPE ofb,bool corrOK,bool fuCandle)
  {
   g_chk.reset();

   // Step 1 - structure cascade built + labels set
   g_chk.step1_timeframeLabelsSet=true;
   g_chk.step1_structureCascade=(HTF_Bias()!=BIAS_NEUTRAL);

   // Step 2 - phase identified + correct (PHASE_3 for new entries)
   g_chk.step2_phaseIdentified=(g_ms.phase>=PHASE_1);
   g_chk.step2_correctPhase=(g_ms.phase==PHASE_3);

   // Step 3 - POI identified + all 4 criteria
   g_chk.step3_poiIdentified=g_ms.hasPOI;
   g_chk.step3_allCriteriaPass=(g_ms.hasPOI && g_ms.activePOI.isValid);

   // Step 4 - liquidity mapped + incoming
   g_chk.step4_liquidityMapped=(ArraySize(g_liquidity)>0);
   g_chk.step4_liquidityIncoming=(g_ms.hasPOI && Liq_HasIncomingToPOI(g_ms.activePOI));

   // Step 5 - 3-shift OFB
   g_chk.step5_ofb1_external=(ofb>=OFB_EXTERNAL);
   g_chk.step5_ofb2_internal=(ofb>=OFB_INTERNAL);
   g_chk.step5_ofb3_final   =(ofb==OFB_FINAL);

   // Step 6 - refined entry + FU candle
   g_chk.step6_entryRefined=(g_ms.hasPOI && g_ms.activePOI.precisionLevel>0.0);
   g_chk.step6_fuCandle=fuCandle;

   // Step 7 - time OK (not dead zone)
   g_chk.step7_timeOK=!(InpEnforceDeadZone && Session_IsDeadZone(_Symbol));
   g_chk.step7_hardTPSet=(!Session_IsNearClose(_Symbol)) || InpAutoHardTP;

   // Step 8 - correlation + news
   g_chk.step8_correlationOK=corrOK;
   g_chk.step8_noImmediateNews=true; // hook: integrate calendar; default allow
  }

//==================================================================
// TRADE STATE MACHINE  (spec section 6)
//==================================================================
void UpdateTradeState(ENUM_OFB_TYPE ofb)
  {
   ENUM_TRADE_STATE s=g_ms.tradeState;

   // open positions take precedence
   if(CountOwnPositions()>0)
     {
      if(g_ms.tradeState<TS_OPEN_INITIAL) g_ms.tradeState=TS_OPEN_INITIAL;
      return;
     }

   switch(s)
     {
      case TS_IDLE:
         if(g_ms.hasPOI && g_ms.activePOI.isValid && g_ms.phase==PHASE_1)
            g_ms.tradeState=TS_POI_WATCH;
         else if(g_ms.hasPOI && g_ms.activePOI.isValid && g_ms.phase>=PRE_PHASE_2A)
            g_ms.tradeState=TS_PRE_PHASE_2A;
         break;

      case TS_POI_WATCH:
         if(!g_ms.hasPOI || !g_ms.activePOI.isValid) g_ms.tradeState=TS_IDLE;
         else if(g_ms.phase>=PRE_PHASE_2A)           g_ms.tradeState=TS_PRE_PHASE_2A;
         break;

      case TS_PRE_PHASE_2A:
         if(g_ms.phase==PHASE_2)      g_ms.tradeState=TS_PHASE_2;
         else if(g_ms.phase==PHASE_1) g_ms.tradeState=TS_POI_WATCH;
         else if(!g_ms.hasPOI)        g_ms.tradeState=TS_IDLE;
         break;

      case TS_PHASE_2:
         if(ofb==OFB_FINAL && g_ms.phase==PHASE_3) g_ms.tradeState=TS_ORDER_FLOW_SHIFT;
         else if(g_ms.phase==PHASE_1)              g_ms.tradeState=TS_POI_WATCH;
         break;

      case TS_ORDER_FLOW_SHIFT:
         // execution module will move us to OPEN_INITIAL on fill
         if(g_ms.phase!=PHASE_3 && CountOwnPositions()==0)
            g_ms.tradeState=TS_IDLE;
         break;

      default:
         if(CountOwnPositions()==0 && g_ms.tradeState>=TS_OPEN_INITIAL)
            g_ms.tradeState=TS_IDLE;
         break;
     }
  }

//==================================================================
// INVALIDATION & SAFETY GUARDS  (spec section 19)
//==================================================================
void InvalidationGuards()
  {
   // POI blown through impulsively -> drop the POI, search deeper next bar
   if(g_ms.hasPOI && PriceBlowsThroughPOI(g_ms.activePOI))
     {
      g_ms.hasPOI=false;
      g_ms.activePOI.isActive=false;
      g_ms.activePOI.isValid=false;
      if(g_ms.tradeState<TS_OPEN_INITIAL) g_ms.tradeState=TS_IDLE;
     }

   // HTF landmark broken against the active POI bias -> invalidate watch
   if(g_ms.hasPOI && CountOwnPositions()==0)
     {
      int dir=(g_ms.activePOI.type==POI_DEMAND?1:-1);
      if(HTFLandmarkBrokenAgainst(dir))
        {
         g_ms.hasPOI=false;
         g_ms.activePOI.isValid=false;
         g_ms.tradeState=TS_IDLE;
        }
     }
  }

//==================================================================
// DAILY / WEEKLY ROLLOVER
//==================================================================
void RolloverChecks()
  {
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   datetime dayKey=(datetime)(dt.year*10000+dt.mon*100+dt.day);
   if(dayKey!=g_dayStamp)
     {
      g_dayStamp=dayKey;
      g_dailyPnL=0.0;
      Session_DailyReset();
     }
   // ISO-ish week stamp (year*100 + week-of-year approximation)
   int doy=dt.day_of_year;
   datetime weekKey=(datetime)(dt.year*100+(doy/7));
   if(weekKey!=g_weekStamp)
     {
      g_weekStamp=weekKey;
      g_weeklyPnL=0.0;
     }
  }

//==================================================================
// CORE ANALYSIS PASS (run on each entry-TF bar close)
//==================================================================
void AnalysisPass()
  {
   g_ms.symbol=_Symbol;

   // 1. daily cycle state
   g_ms.dailyCycleState=Session_GetCurrentState(_Symbol);
   if(g_ms.dailyCycleState==DC_ASIA_RANGE_FORMING) Session_ConfirmDayType();

   // 2. structural cascade (top-down)
   StructuralCascade_Build(_Symbol);
   ENUM_BIAS htf=HTF_Bias();

   // 3. liquidity map
   LiquidityTracker_ScanAndUpdate(_Symbol);

   // 4. POI: identify if we don't currently hold a valid one
   if(!g_ms.hasPOI || !g_ms.activePOI.isActive)
     {
      POI cand;
      cand.isActive=false; cand.isValid=false;
      if(POI_Identify(_Symbol,htf,cand))
        {
         g_ms.activePOI=cand;
         g_ms.hasPOI=true;
        }
     }
   if(g_ms.hasPOI) POIEngine_Validate(g_ms.activePOI);

   // 5. order flow shifts + FU candle
   ENUM_POI_TYPE ptype=(g_ms.hasPOI?g_ms.activePOI.type:POI_NONE);
   ENUM_OFB_TYPE ofb=OFBDetector_CheckShifts(ptype);
   bool fu=(g_ms.hasPOI && OFB_FUCandleDetected(ptype,g_ms.activePOI.precisionLevel));

   // 6. phase engine
   PhaseEngine_Update(g_entryTFIdx,ofb,fu);

   // 7. correlation
   Corr_Update();
   bool corrOK=CorrelationFilter_Check(ptype);

   // 8. checklist
   BuildChecklist(ofb,corrOK,fu);

   // 9. trade state + invalidation
   UpdateTradeState(ofb);
   InvalidationGuards();

   // 10. equity guards
   Risk_CheckEquityGuards(g_dailyPnL,g_weeklyPnL,g_consecLosses,g_haltTrading,g_reduceSizing);

   // 11. attempt entry only when the 3-shift has completed and we are armed
   if(!g_haltTrading && g_ms.tradeState==TS_ORDER_FLOW_SHIFT)
      Execution_AttemptEntry();

   // dashboard line
   Comment(StringFormat(
      "snXper FX | %s %s\nHTF bias: %s  phase: %d  cycle: %d\nPOI: %s valid=%s  OFB: %d  FU:%s\ntradeState: %d  block: %s\ndailyPnL: %.2f  consecLoss: %d  halt:%s",
      _Symbol,EnumToString(g_entryPeriod),
      (htf==BIAS_BULLISH?"BULL":htf==BIAS_BEARISH?"BEAR":"NEUTRAL"),
      (int)g_ms.phase,(int)g_ms.dailyCycleState,
      (g_ms.hasPOI?(ptype==POI_DEMAND?"DEMAND":"SUPPLY"):"none"),
      (g_ms.hasPOI && g_ms.activePOI.isValid?"Y":"N"),
      (int)ofb,(fu?"Y":"N"),
      (int)g_ms.tradeState,g_entryBlock,
      g_dailyPnL,g_consecLosses,(g_haltTrading?"Y":"N")));
  }

//==================================================================
// EVENT HANDLERS  (spec section 18)
//==================================================================
int OnInit()
  {
   g_entryPeriod =PeriodFromMinutes(InpEntryTF);
   g_refinePeriod=PeriodFromMinutes(InpRefinementTF);
   g_entryTFIdx  =TF_IDX_H4;
   if(g_entryPeriod==PERIOD_H1)  g_entryTFIdx=TF_IDX_H1;
   if(g_entryPeriod==PERIOD_M30) g_entryTFIdx=TF_IDX_M30;
   if(g_entryPeriod==PERIOD_M15) g_entryTFIdx=TF_IDX_M15;
   if(g_entryPeriod==PERIOD_D1)  g_entryTFIdx=TF_IDX_D1;

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpDeviation);
   trade.SetTypeFillingBySymbol(_Symbol);
   trade.SetAsyncMode(false);
   sym.Name(_Symbol);

   // initialise state
   g_ms.symbol=_Symbol;
   g_ms.phase=PHASE_1;
   g_ms.tradeState=TS_IDLE;
   g_ms.dailyCycleType=DCT_UNDETERMINED;
   g_ms.hasPOI=false;
   g_active.ticketId=0;
   for(int i=0;i<TF_COUNT;i++){ g_tf[i].currentPhase=PHASE_1; g_tf[i].timeframeLabel=LabelForIdx(i); }
   ArrayResize(g_liquidity,0);
   Session_DailyReset();
   g_rp.accountBalance=gAccount.Balance();
   g_rp.riskPct=InpRiskPct;
   Audit_WriteHeaderIfNew();

   PrintFormat("=== snXper FX EA init === %s entryTF=%s refineTF=%s gold=%s risk=%.2f%%",
               _Symbol,EnumToString(g_entryPeriod),EnumToString(g_refinePeriod),
               (InpIsGold?"Y":"N"),InpRiskPct);
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason){ Comment(""); }

void OnTick()
  {
   // real-time: session H/L stamping, liquidity raids, open-position management
   RolloverChecks();
   Session_OnTick(_Symbol);
   LiquidityTracker_ScanRaids(_Symbol);
   Management_OnTradeClose();
   Management_OnPosition();

   // bar-close driven analysis on the entry timeframe
   datetime bt=iTime(_Symbol,g_entryPeriod,0);
   if(bt!=g_lastBarTime)
     {
      g_lastBarTime=bt;
      AnalysisPass();
     }
  }
