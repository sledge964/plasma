//+------------------------------------------------------------------+
//|                                      MeanReversionEA.mq5         |
//|               Mean Reversion Expert Advisor for MetaTrader 5     |
//|                                                                  |
//|  Strategy: Opens trades when price deviates from a Moving        |
//|  Average by a threshold (fixed % or z-score based). Closes       |
//|  when price reverts back to the MA or hits stop loss.            |
//+------------------------------------------------------------------+
#property copyright   "Mean Reversion EA"
#property link        ""
#property version     "1.00"
#property description "Trades mean reversion: buys below MA by x%, sells above MA by x%."
#property description "Closes positions when price returns to the MA."
#property description "Threshold can be fixed % or z-score based (adaptive)."

#include <Trade\Trade.mqh>

//===================================================================
//  INPUT GROUPS
//===================================================================

//--- Moving Average
input group              "=== Moving Average ==="
input ENUM_TIMEFRAMES    InpTimeframe   = PERIOD_H1;     // Signal Timeframe
input int                InpMAPeriod    = 20;            // MA Period
input ENUM_MA_METHOD     InpMAMethod    = MODE_SMA;      // MA Method (SMA/EMA/SMMA/LWMA)
input ENUM_APPLIED_PRICE InpMAPrice     = PRICE_CLOSE;   // MA Applied Price

//--- Entry Threshold
input group              "=== Entry Threshold ==="
input bool               InpUseZScore   = false;         // Use Z-Score Threshold (false = Fixed %)
input double             InpFixedPct    = 2.0;           // Fixed Threshold % (when Z-Score disabled)
input int                InpZScoreDays  = 30;            // Z-Score Lookback Period (days)
input double             InpZScoreLevel = 2.0;           // Z-Score Entry Level (std deviations, σ)

//--- Stop Loss
input group              "=== Stop Loss ==="
input bool               InpUseSL       = true;          // Enable Stop Loss
input double             InpSLPercent   = 150.0;         // SL Size as % of Threshold Distance (y%)

//--- Trade Management
input group              "=== Trade Management ==="
input int                InpMaxBuys     = 3;             // Max Simultaneous Buy Trades
input int                InpMaxSells    = 3;             // Max Simultaneous Sell Trades
input double             InpLotSize     = 0.10;          // Lot Size per Trade
input ulong              InpMagic       = 123456;        // Magic Number (EA identifier)

//===================================================================
//  GLOBAL STATE
//===================================================================
CTrade   g_trade;
int      g_maHandle  = INVALID_HANDLE;
datetime g_lastBar   = 0;

//+------------------------------------------------------------------+
//| Expert Advisor Initialization                                     |
//+------------------------------------------------------------------+
int OnInit()
{
   //--- Parameter validation
   if(InpMAPeriod < 2)
      { Alert("MA Period must be >= 2"); return INIT_PARAMETERS_INCORRECT; }
   if(InpFixedPct <= 0)
      { Alert("Fixed Threshold % must be > 0"); return INIT_PARAMETERS_INCORRECT; }
   if(InpZScoreDays < 5)
      { Alert("Z-Score Lookback Days must be >= 5"); return INIT_PARAMETERS_INCORRECT; }
   if(InpZScoreLevel <= 0)
      { Alert("Z-Score Level must be > 0"); return INIT_PARAMETERS_INCORRECT; }
   if(InpUseSL && InpSLPercent <= 0)
      { Alert("SL Percent must be > 0 when SL is enabled"); return INIT_PARAMETERS_INCORRECT; }
   if(InpLotSize <= 0)
      { Alert("Lot Size must be > 0"); return INIT_PARAMETERS_INCORRECT; }
   if(InpMaxBuys < 0 || InpMaxSells < 0)
      { Alert("Max trades must be >= 0"); return INIT_PARAMETERS_INCORRECT; }

   //--- Setup trade object
   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints(20);
   g_trade.SetTypeFilling(DetectFillingMode());
   g_trade.LogLevel(LOG_LEVEL_ERRORS);

   //--- Create MA indicator handle
   g_maHandle = iMA(_Symbol, InpTimeframe, InpMAPeriod, 0, InpMAMethod, InpMAPrice);
   if(g_maHandle == INVALID_HANDLE)
   {
      PrintFormat("[MR] Failed to create MA handle. Error: %d", GetLastError());
      return INIT_FAILED;
   }

   //--- Print configuration summary
   string threshDesc = InpUseZScore
      ? StringFormat("Z-Score(%.1fσ, %d days)", InpZScoreLevel, InpZScoreDays)
      : StringFormat("Fixed(%.2f%%)", InpFixedPct);
   string slDesc = InpUseSL
      ? StringFormat("SL at %.0f%% of threshold", InpSLPercent)
      : "SL disabled";

   PrintFormat("[MR] Initialized | %s %s | MA(%d, %s) | Threshold: %s | %s | Lots: %.2f | Max: %d B / %d S",
               _Symbol, EnumToString(InpTimeframe),
               InpMAPeriod, EnumToString(InpMAMethod),
               threshDesc, slDesc,
               InpLotSize, InpMaxBuys, InpMaxSells);
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Expert Advisor Deinitialization                                   |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(g_maHandle != INVALID_HANDLE)
   {
      IndicatorRelease(g_maHandle);
      g_maHandle = INVALID_HANDLE;
   }
}

//+------------------------------------------------------------------+
//| Main tick handler — logic executes once per new bar              |
//+------------------------------------------------------------------+
void OnTick()
{
   //--- Process on new bar open only (avoids re-entry within same bar)
   datetime barTime = iTime(_Symbol, InpTimeframe, 0);
   if(barTime == g_lastBar) return;
   g_lastBar = barTime;

   //--- Calculate bars needed for MA + z-score lookback
   int lookback   = ZScoreLookbackBars();
   int barsNeeded = lookback + InpMAPeriod + 50;

   //--- Fetch MA buffer (series order: index 0 = current forming bar)
   double maBuf[];
   ArraySetAsSeries(maBuf, true);
   int copied = CopyBuffer(g_maHandle, 0, 0, barsNeeded, maBuf);
   if(copied < InpMAPeriod + 2)
   {
      PrintFormat("[MR] Insufficient MA data (%d bars). Need at least %d.", copied, InpMAPeriod + 2);
      return;
   }

   //--- Use the last fully closed bar (index 1)
   double maVal  = maBuf[1];
   double close1 = iClose(_Symbol, InpTimeframe, 1);
   if(maVal <= 0 || close1 <= 0) return;

   //--- Price deviation from MA as percentage (positive = above, negative = below)
   double distPct = (close1 - maVal) / maVal * 100.0;

   //--- Compute entry threshold
   double threshold = ComputeThreshold(maBuf, MathMin(copied, barsNeeded), lookback);
   if(threshold <= 0) return;

   //--- Exit management first (before entering new trades)
   ManageExits(close1, maVal);

   //--- Entry logic
   int buys  = CountPositions(POSITION_TYPE_BUY);
   int sells = CountPositions(POSITION_TYPE_SELL);

   if(distPct <= -threshold && buys < InpMaxBuys)
      OpenTrade(ORDER_TYPE_BUY, maVal, threshold);
   else if(distPct >= threshold && sells < InpMaxSells)
      OpenTrade(ORDER_TYPE_SELL, maVal, threshold);
}

//+------------------------------------------------------------------+
//| Compute entry threshold in percentage terms                       |
//|                                                                  |
//|  Fixed mode:  returns InpFixedPct directly                       |
//|  Z-Score mode: threshold = InpZScoreLevel * StdDev(deviations)   |
//|               where deviations = (close - MA) / MA * 100         |
//+------------------------------------------------------------------+
double ComputeThreshold(const double &maBuf[], int bufSize, int lookback)
{
   if(!InpUseZScore)
      return InpFixedPct;

   //--- Fetch close prices for the same window
   double closeBuf[];
   ArraySetAsSeries(closeBuf, true);
   if(CopyClose(_Symbol, InpTimeframe, 0, bufSize, closeBuf) < bufSize)
   {
      Print("[MR] Not enough close data for z-score. Falling back to fixed threshold.");
      return InpFixedPct;
   }

   //--- Compute mean and variance of % deviations over lookback window
   double sumDev = 0.0;
   double sumSq  = 0.0;
   int    n      = 0;

   // Start from bar 1 (last completed bar) to avoid current forming bar
   for(int i = 1; i <= lookback && i < bufSize; i++)
   {
      if(maBuf[i] <= 0 || closeBuf[i] <= 0) continue;
      double dev = (closeBuf[i] - maBuf[i]) / maBuf[i] * 100.0;
      sumDev += dev;
      sumSq  += dev * dev;
      n++;
   }

   if(n < 20)
   {
      PrintFormat("[MR] Only %d bars available for z-score (need >= 20). Using fixed threshold.", n);
      return InpFixedPct;
   }

   double mean   = sumDev / n;
   double var    = (sumSq / n) - (mean * mean);
   if(var <= 0) return InpFixedPct;

   double stdDev    = MathSqrt(var);
   double threshold = InpZScoreLevel * stdDev;

   PrintFormat("[MR] Z-Score | Bars: %d | Mean: %.4f%% | StdDev: %.4f%% | Threshold: %.4f%%",
               n, mean, stdDev, threshold);
   return threshold;
}

//+------------------------------------------------------------------+
//| Open a buy or sell position with optional stop loss               |
//|                                                                  |
//|  SL distance = (InpSLPercent / 100) * (threshold / 100) * maVal  |
//|  i.e. SL is y% of the threshold distance from entry              |
//+------------------------------------------------------------------+
void OpenTrade(ENUM_ORDER_TYPE dir, double maVal, double threshold)
{
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   long   stops = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);

   //--- Normalize lot size to broker requirements
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double lot     = MathMax(minLot, MathMin(maxLot, MathRound(InpLotSize / stepLot) * stepLot));

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double price, sl = 0.0;

   if(dir == ORDER_TYPE_BUY)
   {
      price = ask;
      if(InpUseSL)
      {
         //--- SL = entry - (y% of threshold distance)
         double slDist = (InpSLPercent / 100.0) * (threshold / 100.0) * maVal;
         sl = NormalizeDouble(price - slDist, _Digits);
         //--- Enforce broker minimum stop distance
         double minStopPrice = price - stops * point;
         if(sl > minStopPrice) sl = NormalizeDouble(minStopPrice - point, _Digits);
         if(sl <= 0) sl = 0; // fallback: disable SL if result invalid
      }
   }
   else // SELL
   {
      price = bid;
      if(InpUseSL)
      {
         //--- SL = entry + (y% of threshold distance)
         double slDist = (InpSLPercent / 100.0) * (threshold / 100.0) * maVal;
         sl = NormalizeDouble(price + slDist, _Digits);
         //--- Enforce broker minimum stop distance
         double minStopPrice = price + stops * point;
         if(sl < minStopPrice) sl = NormalizeDouble(minStopPrice + point, _Digits);
      }
   }

   string comment = StringFormat("MR_%s|Thr=%.3f%%|SL=%.0f%%",
                                 dir == ORDER_TYPE_BUY ? "Buy" : "Sell",
                                 threshold, InpSLPercent);

   bool ok = (dir == ORDER_TYPE_BUY)
             ? g_trade.Buy(lot, _Symbol, price, sl, 0.0, comment)
             : g_trade.Sell(lot, _Symbol, price, sl, 0.0, comment);

   if(ok)
      PrintFormat("[MR] %s opened | Ticket: %d | Price: %.*f | MA: %.*f | Threshold: %.3f%% | SL: %.*f",
                  dir == ORDER_TYPE_BUY ? "BUY" : "SELL",
                  (int)g_trade.ResultOrder(),
                  _Digits, price,
                  _Digits, maVal,
                  threshold,
                  _Digits, sl);
   else
      PrintFormat("[MR] %s FAILED | Error: %d | Retcode: %d (%s)",
                  dir == ORDER_TYPE_BUY ? "BUY" : "SELL",
                  GetLastError(),
                  (int)g_trade.ResultRetcode(),
                  g_trade.ResultRetcodeDescription());
}

//+------------------------------------------------------------------+
//| Close positions when price reverts back through the MA            |
//|                                                                  |
//|  BUY  close condition: close >= MA (price returned to or above)  |
//|  SELL close condition: close <= MA (price returned to or below)  |
//+------------------------------------------------------------------+
void ManageExits(double close1, double maVal)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket <= 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;

      ENUM_POSITION_TYPE pType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

      bool doClose = (pType == POSITION_TYPE_BUY  && close1 >= maVal) ||
                     (pType == POSITION_TYPE_SELL && close1 <= maVal);

      if(doClose)
      {
         if(g_trade.PositionClose(ticket))
            PrintFormat("[MR] Closed #%d (MA reversion) | Close: %.*f | MA: %.*f",
                        (int)ticket, _Digits, close1, _Digits, maVal);
         else
            PrintFormat("[MR] Close #%d failed | Error: %d", (int)ticket, GetLastError());
      }
   }
}

//+------------------------------------------------------------------+
//| Count EA-owned open positions by type for this symbol            |
//+------------------------------------------------------------------+
int CountPositions(ENUM_POSITION_TYPE posType)
{
   int count = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(PositionGetTicket(i) <= 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == posType)
         count++;
   }
   return count;
}

//+------------------------------------------------------------------+
//| Convert InpZScoreDays to bars for the selected timeframe         |
//+------------------------------------------------------------------+
int ZScoreLookbackBars()
{
   long tfSec  = (long)PeriodSeconds(InpTimeframe);
   long daySec = (long)PeriodSeconds(PERIOD_D1); // 86400 seconds
   if(tfSec <= 0) return 200;
   int bars = (int)MathCeil((double)(InpZScoreDays * daySec) / tfSec);
   return MathMax(bars, 20);
}

//+------------------------------------------------------------------+
//| Detect the broker's supported order filling mode                  |
//+------------------------------------------------------------------+
ENUM_ORDER_TYPE_FILLING DetectFillingMode()
{
   uint filling = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((filling & SYMBOL_FILLING_IOC) == SYMBOL_FILLING_IOC) return ORDER_FILLING_IOC;
   if((filling & SYMBOL_FILLING_FOK) == SYMBOL_FILLING_FOK) return ORDER_FILLING_FOK;
   return ORDER_FILLING_RETURN;
}
//+------------------------------------------------------------------+
